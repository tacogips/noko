"""Offline fixture agent for check.py: the Claude and Codex parts of
tests/delegate_agents/fake.py with a `stall` scenario.

The executable's name selects a dialect. It reads `<self>.cfg` (JSON: scenario)
beside the executable and appends to `<self>.obs` its argv, process ID and
group, HOME and every stdin line. A stalled fixture ends itself after 40 s. It
has no provider, credential or network.
"""
import json
import os
import sys
import time

SELF = os.path.abspath(sys.argv[0])
ARGS = sys.argv[1:]
with open(SELF + ".cfg", encoding="utf-8") as handle:
    CFG = json.load(handle)
SCENARIO = CFG.get("scenario", "ok")
NAME = os.path.basename(SELF)
STALL_SECONDS = 40


def note(**record):
    data = (json.dumps(record) + "\n").encode()
    fd = os.open(SELF + ".obs", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(fd, data)
    os.close(fd)


def send(obj):
    data = (json.dumps(obj, separators=(",", ":"), ensure_ascii=False) + "\n").encode()
    while data:
        data = data[os.write(1, data):]


def lines():
    for raw in sys.stdin:
        note(stdin=raw.rstrip("\n"))
        yield raw


def stall():
    time.sleep(STALL_SECONDS)
    sys.exit(94)


def claude(read):
    next(read)
    mode = ARGS[ARGS.index("--permission-mode") + 1] if "--permission-mode" in ARGS else "default"
    model = ARGS[ARGS.index("--model") + 1] if "--model" in ARGS else "claude-test-1"
    send({"type": "system", "subtype": "init", "session_id": "s", "model": model, "permissionMode": mode})
    if SCENARIO == "stall":
        send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "A", "name": "Bash"}]}})
        send({"type": "stream_event", "session_id": "s", "event": {
            "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "working"}}})
        stall()
    if SCENARIO == "fail":
        send({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": "s",
              "result": "no"})
        return
    send({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": "answer",
          "total_cost_usd": 0.5, "stop_reason": "end_turn",
          "usage": {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5,
                    "output_tokens": 2},
          "modelUsage": {model: {"contextWindow": 200000}}})


def codex(read):
    next(read)
    send({"id": 1, "result": {}})
    next(read)
    thread = json.loads(next(read))["params"]
    echo = {"read-only": "readOnly", "workspace-write": "workspaceWrite",
            "danger-full-access": "dangerFullAccess"}[thread["sandbox"]]
    send({"id": 2, "result": {"thread": {"id": "thr-1"}, "model": thread.get("model", ""),
                              "sandbox": {"type": echo}}})
    next(read)
    send({"id": 3, "result": {"turn": {"id": "turn-1"}}})
    scope = {"threadId": "thr-1", "turnId": "turn-1"}
    send({"method": "item/agentMessage/delta", "params": {**scope, "itemId": "m", "delta": "answer"}})
    send({"method": "turn/completed", "params": {"threadId": "thr-1",
                                                  "turn": {"id": "turn-1", "status": "completed"}}})
    for _ in read:
        pass


def main():
    note(argv=ARGS, pid=os.getpid(), pgid=os.getpgrp(), home=os.environ.get("HOME", ""))
    dialect = {"claude": claude, "codex": codex}.get(NAME)
    if dialect is None:
        sys.exit(96)
    dialect(lines())


main()
