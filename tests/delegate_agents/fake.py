"""Offline fixture agent for check.py, extending tests/full_access/fake.py.

The executable's name selects a dialect (claude, codex, agy, cursor, pi, acp).
It reads `<self>.cfg` (JSON: scenario, answer_file, db, models) beside the
executable and appends what it saw to `<self>.obs`: its argv, process ID and
group, every stdin line and, when `db` names the drone database, the states of
the rows that exist when it starts. A stalled fixture ends itself after 40 s.
It has no provider, credential or network.

Custody, for a harness that opts in: a fixture and the child it spawns hold a
shared lock on `fixture.lock` beside the executable until they exit, and both
end when the file `closed` appears there, also before anything was logged. The
harness writes `closed` and then takes the lock exclusively
(tests/owned.py wait_unlocked). Without `closed` nothing changes. The file is
self-contained: it is copied into the fixture executable.
"""
import fcntl
import json
import os
import sqlite3
import subprocess
import sys
import threading
import time

SELF = os.path.abspath(sys.argv[0])
CLOSED = os.path.join(os.path.dirname(SELF), "closed")
# Taken before `closed` is looked at: a harness that did not wait for this
# fixture wrote `closed` before.
ALIVE = os.open(os.path.join(os.path.dirname(SELF), "fixture.lock"), os.O_WRONLY | os.O_CREAT, 0o600)
fcntl.flock(ALIVE, fcntl.LOCK_SH)
if os.path.exists(CLOSED):
    os._exit(143)
ARGS = sys.argv[1:]
with open(SELF + ".cfg", encoding="utf-8") as handle:
    CFG = json.load(handle)
SCENARIO = CFG.get("scenario", "ok")
NAME = os.path.basename(SELF)
STALL_SECONDS = 40
# The child of a stalled turn. It ends on `closed` or after the stall.
CHILD = """import os, sys, time
end = time.monotonic() + float(sys.argv[2])
while not os.path.exists(sys.argv[1]) and time.monotonic() < end:
    time.sleep(0.02)
"""


def watch_closed():
    while not os.path.exists(CLOSED):
        time.sleep(0.02)
    os._exit(143)


threading.Thread(target=watch_closed, daemon=True).start()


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


def answer():
    path = CFG.get("answer_file")
    if path:
        with open(path, "rb") as f:
            return f.read().decode("utf-8")
    return f"answer-of-{NAME}"


def rows_at_start():
    db = CFG.get("db")
    if not db or not os.path.exists(db):
        return
    con = sqlite3.connect(f"file:{db}?mode=ro", uri=True, timeout=5)
    try:
        note(rows=[list(r) for r in con.execute("SELECT id, state FROM drones ORDER BY id")])
    finally:
        con.close()


def wait_for_release():
    end = time.monotonic() + STALL_SECONDS
    while time.monotonic() < end:
        if os.path.exists(SELF + ".release"):
            return
        time.sleep(0.02)
    sys.exit(94)


def stall():
    if SCENARIO in ("stall_with_child", "die_before_note"):
        # It inherits the lock, so that its exit is witnessed too.
        child = subprocess.Popen([sys.executable, "-I", "-B", "-c", CHILD, CLOSED, str(STALL_SECONDS)],
                                 pass_fds=(ALIVE,))
        if SCENARIO == "die_before_note":
            os._exit(9)
        note(child=child.pid)
    time.sleep(STALL_SECONDS)
    sys.exit(94)


def claude(read):
    next(read)
    mode = ARGS[ARGS.index("--permission-mode") + 1] if "--permission-mode" in ARGS else "default"
    model = ARGS[ARGS.index("--model") + 1] if "--model" in ARGS else ""
    send({"type": "system", "subtype": "init", "session_id": "s", "model": model, "permissionMode": mode})
    if SCENARIO in ("stall", "stall_with_child", "tool_then_fail"):
        send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "A", "name": "Bash"}]}})
    if SCENARIO in ("stall", "stall_with_child", "gate"):
        send({"type": "stream_event", "session_id": "s", "event": {
            "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": "working"}}})
    if SCENARIO in ("stall", "stall_with_child", "die_before_note"):
        stall()
    if SCENARIO == "gate":
        wait_for_release()
    if SCENARIO in ("fail", "tool_then_fail"):
        send({"type": "result", "subtype": "error_during_execution", "is_error": True, "session_id": "s",
              "result": "no"})
        return
    text = answer()
    send({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.5, "stop_reason": "end_turn",
          "usage": {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5,
                    "output_tokens": 2},
          "modelUsage": {model or "m": {"contextWindow": 200000}}})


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
    send({"method": "item/agentMessage/delta", "params": {**scope, "itemId": "m", "delta": answer()}})
    send({"method": "turn/completed", "params": {"threadId": "thr-1",
                                                  "turn": {"id": "turn-1", "status": "completed"}}})
    for _ in read:
        pass


def cursor(read):
    send({"type": "system", "subtype": "init", "session_id": "sess-1"})
    send({"type": "assistant", "subtype": "delta", "text": "working"})
    send({"type": "result", "subtype": "success", "session_id": "sess-1", "result": answer()})


def pi(read):
    for raw in read:
        command = json.loads(raw)
        kind, ident = command.get("type"), command.get("id")

        def respond(data):
            send({"type": "response", "id": ident, "command": kind, "success": True, "data": data})

        if kind == "get_state":
            respond({})
        elif kind == "set_model":
            respond({"provider": "openrouter", "modelId": command.get("modelId")})
        elif kind == "prompt":
            respond({"disposition": "started"})
            send({"type": "message_update", "assistantMessageEvent": {"type": "text_delta", "delta": answer()}})
            send({"type": "agent_settled"})


def acp(read):
    ask = json.loads(next(read))
    version = ask["params"]["protocolVersion"]
    send({"jsonrpc": "2.0", "id": ask["id"],
          "result": {"protocolVersion": version, "agentCapabilities": {}}})
    ask = json.loads(next(read))
    offered = [{"modelId": "other"}] + [{"modelId": m} for m in CFG.get("models", [])]
    send({"jsonrpc": "2.0", "id": ask["id"], "result": {"sessionId": "s1", "models": {
        "currentModelId": "other", "availableModels": offered}}})
    ask = json.loads(next(read))
    if ask["method"] == "session/set_model":
        send({"jsonrpc": "2.0", "id": ask["id"], "result": {}})
        ask = json.loads(next(read))
    send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": {
        "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": answer()}}}})
    if version == 2:
        send({"jsonrpc": "2.0", "id": ask["id"], "result": {}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": "s1", "update": {
            "sessionUpdate": "state_update", "state": "idle", "stopReason": "end_turn"}}})
    else:
        send({"jsonrpc": "2.0", "id": ask["id"], "result": {"stopReason": "end_turn"}})
    for _ in read:
        pass


def main():
    note(argv=ARGS, pid=os.getpid(), pgid=os.getpgrp(), cwd=os.getcwd())
    rows_at_start()
    dialect = {"claude": claude, "codex": codex, "agy": acp, "cursor": cursor, "pi": pi, "acp": acp}.get(NAME)
    if dialect is None:
        sys.exit(96)
    dialect(lines())


main()
