#!/usr/bin/env python3
"""Streaming Ollama metadata proxy for Local LLM Monitor.

The proxy listens only on loopback. It forwards request/response bytes unchanged
at the HTTP payload level and records timing/token metadata, never prompt or
generated text.
"""

import argparse
import datetime as _datetime
import fcntl
import http.client
import json
import os
import signal
import socket
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


EVENT_LIMIT_BYTES = 10 * 1024 * 1024
HOP_HEADERS = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization",
    "te", "trailers", "transfer-encoding", "upgrade", "content-length", "host",
}
INSTRUMENTED_PATHS = {
    "/api/generate", "/api/chat", "/api/embed", "/api/embeddings",
    "/v1/chat/completions", "/v1/completions", "/v1/embeddings",
}


def utc_now():
    return _datetime.datetime.now(_datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def event_path():
    configured = os.environ.get("LLM_MONITOR_EVENT_FILE")
    if configured:
        return os.path.expanduser(configured)
    return os.path.expanduser("~/Library/Application Support/Local LLM Monitor/events.jsonl")


def append_event(event):
    path = event_path()
    os.makedirs(os.path.dirname(path), exist_ok=True)
    payload = json.dumps(event, separators=(",", ":"), ensure_ascii=False) + "\n"
    with open(path, "a+", encoding="utf-8") as handle:
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        handle.seek(0, os.SEEK_END)
        if handle.tell() > EVENT_LIMIT_BYTES:
            handle.seek(0)
            handle.truncate()
        handle.write(payload)
        handle.flush()
        os.fsync(handle.fileno())
        fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def numeric(value):
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        return value
    return None


def safe_rate(count, duration_ns):
    count = numeric(count)
    duration_ns = numeric(duration_ns)
    if count is None or duration_ns is None or duration_ns <= 0:
        return None
    return round(count / (duration_ns / 1_000_000_000), 3)


def model_from_payload(payload):
    if not isinstance(payload, dict):
        return None
    model = payload.get("model")
    return str(model) if model else None


def final_metrics(payload, request_payload):
    if not isinstance(payload, dict):
        payload = {}
    if not isinstance(request_payload, dict):
        request_payload = {}

    usage = payload.get("usage") if isinstance(payload.get("usage"), dict) else {}
    prompt_tokens = numeric(payload.get("prompt_eval_count"))
    generated_tokens = numeric(payload.get("eval_count"))
    if prompt_tokens is None:
        prompt_tokens = numeric(usage.get("prompt_tokens"))
    if generated_tokens is None:
        generated_tokens = numeric(usage.get("completion_tokens"))

    context = payload.get("context")
    context_used = len(context) if isinstance(context, list) else None
    if context_used is None and prompt_tokens is not None:
        context_used = int(prompt_tokens + (generated_tokens or 0))

    options = request_payload.get("options") if isinstance(request_payload.get("options"), dict) else {}
    context_limit = numeric(options.get("num_ctx"))
    result = {
        "prompt_tokens": prompt_tokens,
        "generated_tokens": generated_tokens,
        "context_used": context_used,
        "context_limit": context_limit,
        "tokens_per_second": safe_rate(generated_tokens, payload.get("eval_duration")),
        "prompt_tokens_per_second": safe_rate(prompt_tokens, payload.get("prompt_eval_duration")),
    }
    return {key: value for key, value in result.items() if value is not None}


class MonitorServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, address, handler, upstream_host, upstream_port, parent_pid):
        super().__init__(address, handler)
        self.upstream_host = upstream_host
        self.upstream_port = upstream_port
        self.parent_pid = parent_pid
        self.started_at = time.time()


class ProxyHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "LocalLLMMonitor/1.0"

    def log_message(self, _format, *_args):
        return

    def _json_response(self, status, payload):
        data = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Connection", "close")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(data)
        self.close_connection = True

    def do_OPTIONS(self):
        self.send_response(204)
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "*")
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_HEAD(self):
        if self.path == "/_monitor/health":
            self._json_response(200, {"ok": True})
        else:
            self._forward()

    def do_GET(self):
        if self.path == "/_monitor/health":
            self._json_response(200, {
                "ok": True,
                "pid": os.getpid(),
                "upstream": "%s:%s" % (self.server.upstream_host, self.server.upstream_port),
                "uptime_seconds": round(time.time() - self.server.started_at, 1),
                "records_content": False,
            })
        else:
            self._forward()

    def do_POST(self):
        self._forward()

    def do_PUT(self):
        self._forward()

    def do_DELETE(self):
        self._forward()

    def _read_request_body(self):
        length = self.headers.get("Content-Length")
        if length is None:
            return b""
        try:
            size = int(length)
        except ValueError:
            raise ValueError("Invalid Content-Length")
        if size < 0 or size > 256 * 1024 * 1024:
            raise ValueError("Request body is too large")
        return self.rfile.read(size)

    def _request_payload(self, body):
        if not body:
            return {}
        content_type = self.headers.get("Content-Type", "")
        if "json" not in content_type and not self.path.startswith(("/api/", "/v1/")):
            return {}
        try:
            value = json.loads(body.decode("utf-8"))
            return value if isinstance(value, dict) else {}
        except (UnicodeDecodeError, json.JSONDecodeError):
            return {}

    def _event_base(self, request_id, model, payload):
        task_id = self.headers.get("X-LLM-Task-ID") or request_id
        event = {
            "id": request_id,
            "task_id": task_id,
            "timestamp": utc_now(),
            "source": "ollama-proxy",
            "model": model,
            "endpoint": self.path.split("?", 1)[0],
            "confidence": "measured",
        }
        optional = {
            "agent_id": self.headers.get("X-LLM-Agent-ID"),
            "parent_id": self.headers.get("X-LLM-Parent-ID"),
            "scheduled_for": self.headers.get("X-LLM-Scheduled-For"),
            "context_limit": (payload.get("options") or {}).get("num_ctx") if isinstance(payload.get("options"), dict) else None,
        }
        event.update({key: value for key, value in optional.items() if value is not None})
        return event

    def _parse_response_records(self, chunk, buffer, latest):
        buffer += chunk
        while b"\n" in buffer:
            line, buffer = buffer.split(b"\n", 1)
            line = line.strip()
            if line.startswith(b"data:"):
                line = line[5:].strip()
            if not line or line == b"[DONE]":
                continue
            try:
                record = json.loads(line.decode("utf-8"))
                if isinstance(record, dict):
                    latest = record
            except (UnicodeDecodeError, json.JSONDecodeError):
                pass
        return buffer, latest

    def _forward(self):
        started = time.monotonic()
        path_only = self.path.split("?", 1)[0]
        instrument = path_only in INSTRUMENTED_PATHS
        request_id = str(uuid.uuid4())
        try:
            body = self._read_request_body()
        except ValueError as error:
            self._json_response(400, {"error": str(error)})
            return
        request_payload = self._request_payload(body)
        model = model_from_payload(request_payload)
        base_event = self._event_base(request_id, model, request_payload)

        if instrument:
            event = dict(base_event)
            event.update({
                "type": "request.started",
                "title": "%s request started" % (model or "Ollama"),
                "detail": "Streaming through the local metadata bridge; content is not recorded.",
                "status": "running",
                "phase": "prompt_evaluation",
            })
            append_event(event)

        connection = http.client.HTTPConnection(self.server.upstream_host, self.server.upstream_port, timeout=600)
        upstream_headers = {}
        for key, value in self.headers.items():
            if key.lower() not in HOP_HEADERS and not key.lower().startswith("x-llm-"):
                upstream_headers[key] = value
        upstream_headers["Host"] = "%s:%s" % (self.server.upstream_host, self.server.upstream_port)
        if body:
            upstream_headers["Content-Length"] = str(len(body))

        try:
            connection.request(self.command, self.path, body=body or None, headers=upstream_headers)
            response = connection.getresponse()
        except (OSError, http.client.HTTPException) as error:
            elapsed = round((time.monotonic() - started) * 1000, 1)
            if instrument:
                event = dict(base_event)
                event.update({
                    "timestamp": utc_now(),
                    "type": "request.failed",
                    "title": "%s request failed" % (model or "Ollama"),
                    "detail": "Upstream Ollama is unavailable: %s" % error,
                    "status": "failed",
                    "duration_ms": elapsed,
                })
                append_event(event)
            self._json_response(502, {"error": "Unable to reach Ollama at %s:%s" % (self.server.upstream_host, self.server.upstream_port)})
            connection.close()
            return

        self.send_response(response.status, response.reason)
        for key, value in response.getheaders():
            if key.lower() not in HOP_HEADERS:
                self.send_header(key, value)
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Access-Control-Allow-Origin", "*")
        self.end_headers()

        latest_record = None
        response_buffer = b""
        cancelled = False
        try:
            read_chunk = getattr(response, "read1", response.read)
            while True:
                chunk = read_chunk(8192)
                if not chunk:
                    break
                response_buffer, latest_record = self._parse_response_records(chunk, response_buffer, latest_record)
                self.wfile.write(("%X\r\n" % len(chunk)).encode("ascii"))
                self.wfile.write(chunk)
                self.wfile.write(b"\r\n")
                self.wfile.flush()
            if response_buffer.strip():
                line = response_buffer.strip()
                if line.startswith(b"data:"):
                    line = line[5:].strip()
                try:
                    record = json.loads(line.decode("utf-8"))
                    if isinstance(record, dict):
                        latest_record = record
                except (UnicodeDecodeError, json.JSONDecodeError):
                    pass
            self.wfile.write(b"0\r\n\r\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, socket.timeout):
            cancelled = True
        finally:
            response.close()
            connection.close()

        if instrument:
            elapsed = round((time.monotonic() - started) * 1000, 1)
            event = dict(base_event)
            if cancelled:
                event.update({
                    "timestamp": utc_now(),
                    "type": "request.cancelled",
                    "title": "%s request cancelled" % (model or "Ollama"),
                    "detail": "The client closed the streaming response.",
                    "status": "cancelled",
                    "duration_ms": elapsed,
                })
            elif response.status >= 400:
                event.update({
                    "timestamp": utc_now(),
                    "type": "request.failed",
                    "title": "%s request failed" % (model or "Ollama"),
                    "detail": "Ollama returned HTTP %s." % response.status,
                    "status": "failed",
                    "duration_ms": elapsed,
                })
            else:
                event.update({
                    "timestamp": utc_now(),
                    "type": "request.completed",
                    "title": "%s request completed" % (model or "Ollama"),
                    "detail": "Token counts and timing were captured; content was not recorded.",
                    "status": "completed",
                    "duration_ms": elapsed,
                })
                event.update(final_metrics(latest_record, request_payload))
            append_event(event)


def parent_watchdog(server, parent_pid):
    if not parent_pid:
        return
    while True:
        time.sleep(2)
        try:
            os.kill(parent_pid, 0)
        except OSError:
            server.shutdown()
            return


def main():
    parser = argparse.ArgumentParser(description="Local metadata-only Ollama monitoring proxy")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=int(os.environ.get("OLLAMA_MONITOR_PORT", "11435")))
    parser.add_argument("--upstream-host", default=os.environ.get("OLLAMA_UPSTREAM_HOST", "127.0.0.1"))
    parser.add_argument("--upstream-port", type=int, default=int(os.environ.get("OLLAMA_UPSTREAM_PORT", "11434")))
    parser.add_argument("--parent-pid", type=int, default=0)
    args = parser.parse_args()

    server = MonitorServer((args.host, args.port), ProxyHandler, args.upstream_host, args.upstream_port, args.parent_pid)
    signal.signal(signal.SIGTERM, lambda *_args: threading.Thread(target=server.shutdown, daemon=True).start())
    signal.signal(signal.SIGINT, lambda *_args: threading.Thread(target=server.shutdown, daemon=True).start())
    if args.parent_pid:
        threading.Thread(target=parent_watchdog, args=(server, args.parent_pid), daemon=True).start()
    try:
        server.serve_forever(poll_interval=0.5)
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
