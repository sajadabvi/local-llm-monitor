#!/usr/bin/env python3
import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, _format, *_args):
        return

    def do_GET(self):
        payloads = {
            "/api/version": {"version": "test"},
            "/api/tags": {"models": [{"name": "test-model:latest", "size": 1024}]},
            "/api/ps": {"models": [{"name": "test-model:latest", "size": 1024, "size_vram": 1024, "context_length": 8192}]},
        }
        payload = payloads.get(self.path)
        if payload is None:
            self.send_error(404)
            return
        data = json.dumps(payload).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        size = int(self.headers.get("Content-Length", "0"))
        request = json.loads(self.rfile.read(size) or b"{}")
        if self.path != "/api/generate":
            self.send_error(404)
            return
        records = [
            {"model": request.get("model"), "response": "hello", "done": False},
            {
                "model": request.get("model"), "response": "", "done": True,
                "context": [1, 2, 3, 4, 5], "prompt_eval_count": 3,
                "prompt_eval_duration": 100_000_000, "eval_count": 2,
                "eval_duration": 200_000_000,
            },
        ]
        self.send_response(200)
        self.send_header("Content-Type", "application/x-ndjson")
        self.send_header("Transfer-Encoding", "chunked")
        self.end_headers()
        for record in records:
            chunk = (json.dumps(record) + "\n").encode("utf-8")
            self.wfile.write(("%X\r\n" % len(chunk)).encode("ascii"))
            self.wfile.write(chunk + b"\r\n")
            self.wfile.flush()
        self.wfile.write(b"0\r\n\r\n")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    args = parser.parse_args()
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()

