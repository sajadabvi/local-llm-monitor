#!/usr/bin/env python3
"""Emit task, agent, schedule, and context events to Local LLM Monitor."""

import argparse
import datetime as _datetime
import fcntl
import json
import os
import sys
import uuid


EVENT_LIMIT_BYTES = 10 * 1024 * 1024
STATE_MAP = {
    "start": "started", "started": "started", "run": "started", "running": "started",
    "queue": "queued", "queued": "queued", "schedule": "scheduled", "scheduled": "scheduled",
    "complete": "completed", "completed": "completed", "done": "completed",
    "fail": "failed", "failed": "failed", "cancel": "cancelled", "cancelled": "cancelled",
    "update": "updated", "updated": "updated",
}


def utc_now():
    return _datetime.datetime.now(_datetime.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def default_event_path():
    configured = os.environ.get("LLM_MONITOR_EVENT_FILE")
    if configured:
        return os.path.expanduser(configured)
    return os.path.expanduser("~/Library/Application Support/Local LLM Monitor/events.jsonl")


def append_event(path, event):
    path = os.path.expanduser(path)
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


def add_common_arguments(parser, require_title=True):
    parser.add_argument("--id", dest="event_id", help="Stable task/agent ID; reuse it for completion or failure")
    parser.add_argument("--title", required=require_title, help="Short human-readable activity title")
    parser.add_argument("--detail", help="Optional metadata-only detail")
    parser.add_argument("--model", help="Ollama model name or tag")
    parser.add_argument("--parent-id", help="Parent task or agent ID")
    parser.add_argument("--agent-id", help="Owning agent ID")
    parser.add_argument("--timestamp", help="ISO-8601 event time; defaults to now")
    parser.add_argument("--event-file", default=default_event_path(), help="Override events.jsonl location")


def compact(mapping):
    return {key: value for key, value in mapping.items() if value is not None}


def normalize_state(value):
    normalized = STATE_MAP.get(value.lower())
    if not normalized:
        raise ValueError("Unsupported state: %s" % value)
    return normalized


def event_for_run(args):
    state = normalize_state(args.state)
    event_id = args.event_id or str(uuid.uuid4())
    kind = args.command
    status = "running" if state == "started" else state
    return compact({
        "id": event_id,
        "task_id": event_id,
        "timestamp": args.timestamp or utc_now(),
        "type": "%s.%s" % (kind, state),
        "title": args.title,
        "detail": args.detail,
        "model": args.model,
        "parent_id": args.parent_id,
        "agent_id": args.agent_id,
        "scheduled_for": getattr(args, "at", None),
        "status": status,
        "confidence": "measured",
        "source": "monitorctl",
    })


def event_for_context(args):
    event_id = args.event_id or str(uuid.uuid4())
    return compact({
        "id": event_id,
        "timestamp": args.timestamp or utc_now(),
        "type": "context.updated",
        "title": args.title or "%s context updated" % args.model,
        "detail": args.detail,
        "model": args.model,
        "context_used": args.used,
        "context_limit": args.limit,
        "tokens_per_second": args.tokens_per_second,
        "prompt_tokens_per_second": args.prompt_tokens_per_second,
        "status": "running",
        "confidence": "measured",
        "source": "monitorctl",
    })


def event_for_emit(args):
    event_id = args.event_id or str(uuid.uuid4())
    return compact({
        "id": event_id,
        "task_id": args.task_id,
        "timestamp": args.timestamp or utc_now(),
        "type": args.type,
        "title": args.title,
        "detail": args.detail,
        "model": args.model,
        "parent_id": args.parent_id,
        "agent_id": args.agent_id,
        "status": args.status,
        "scheduled_for": args.at,
        "context_used": args.context_used,
        "context_limit": args.context_limit,
        "prompt_tokens": args.prompt_tokens,
        "generated_tokens": args.generated_tokens,
        "tokens_per_second": args.tokens_per_second,
        "duration_ms": args.duration_ms,
        "confidence": args.confidence,
        "source": "monitorctl",
    })


def make_parser():
    parser = argparse.ArgumentParser(
        prog="monitorctl",
        description="Send metadata-only orchestration events to Local LLM Monitor",
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    for kind in ("task", "agent", "subagent", "tool"):
        command = subparsers.add_parser(kind, help="Record a %s lifecycle event" % kind)
        command.add_argument("state", help="start, queue, complete, fail, cancel, or update")
        add_common_arguments(command)

    schedule = subparsers.add_parser("schedule", help="Record a scheduled task lifecycle event")
    schedule.add_argument("state", help="schedule, start, complete, fail, or cancel")
    schedule.add_argument("--at", help="ISO-8601 next/scheduled run time")
    add_common_arguments(schedule)

    context = subparsers.add_parser("context", help="Record current context and token rate for a model")
    context.add_argument("--model", required=True)
    context.add_argument("--used", type=int, required=True)
    context.add_argument("--limit", type=int)
    context.add_argument("--tokens-per-second", type=float)
    context.add_argument("--prompt-tokens-per-second", type=float)
    context.add_argument("--id", dest="event_id")
    context.add_argument("--title")
    context.add_argument("--detail")
    context.add_argument("--timestamp")
    context.add_argument("--event-file", default=default_event_path())

    emit = subparsers.add_parser("emit", help="Record a custom structured event")
    emit.add_argument("type", help="Event type, for example task.started")
    emit.add_argument("--title", required=True)
    emit.add_argument("--id", dest="event_id")
    emit.add_argument("--task-id")
    emit.add_argument("--detail")
    emit.add_argument("--model")
    emit.add_argument("--parent-id")
    emit.add_argument("--agent-id")
    emit.add_argument("--status", default="updated")
    emit.add_argument("--at")
    emit.add_argument("--context-used", type=int)
    emit.add_argument("--context-limit", type=int)
    emit.add_argument("--prompt-tokens", type=int)
    emit.add_argument("--generated-tokens", type=int)
    emit.add_argument("--tokens-per-second", type=float)
    emit.add_argument("--duration-ms", type=float)
    emit.add_argument("--confidence", choices=("measured", "reported", "inferred", "unavailable"), default="measured")
    emit.add_argument("--timestamp")
    emit.add_argument("--event-file", default=default_event_path())
    return parser


def main():
    parser = make_parser()
    args = parser.parse_args()
    try:
        if args.command == "context":
            event = event_for_context(args)
        elif args.command == "emit":
            event = event_for_emit(args)
        else:
            event = event_for_run(args)
    except ValueError as error:
        parser.error(str(error))
        return 2
    append_event(args.event_file, event)
    print(json.dumps({"ok": True, "id": event["id"], "type": event["type"], "event_file": os.path.expanduser(args.event_file)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
