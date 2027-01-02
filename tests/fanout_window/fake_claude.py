"""Offline Claude stream-json fixture for the sliding fanout window checks.

Installed as an executable named `claude`. No network, no credential, no
terminal. Nothing is read from HOME. The prompt carries the item token
`@@K@@` (K is the operand index) and the fixture answers `rK`.

REPLACED at install: __RECORD__ is the absolute record directory.

Evidence, all under RECORD and never inferred from time:
  ledger.log     one line per event, appended atomically: `start K PID` right
                 after the prompt is read and `finish K PID` right before the
                 reply is written
  started-K      created exclusively at start, a second start of K is a
                 `dup K PID` ledger line
  control.json   optional {"hold": {"K": "start-J" | "release"},
                 "fail": [K, ...]}. A held item waits until started-J exists
                 or release-K exists, then continues. A failing item exits 7
                 right after its start and before any reply.
The bounded wait only keeps a broken run from hanging, it proves nothing.
"""
import json
import os
import re
import sys
import time

RECORD = "__RECORD__"
# The one model this fixture answers for, written independently of the harness.
MODEL = "claude-sonnet-5-6"
WAIT_LIMIT = 40.0


# The real CLI echoes its permission mode, and a tool level requires the echo.
def permission_echo():
    if "--permission-mode" not in sys.argv[:-1]:
        return {}
    return {"permissionMode": sys.argv[sys.argv.index("--permission-mode") + 1]}


def append(line):
    fd = os.open(os.path.join(RECORD, "ledger.log"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(fd, (line + "\n").encode())
    os.close(fd)


def control():
    path = os.path.join(RECORD, "control.json")
    if not os.path.exists(path):
        return {}
    with open(path) as handle:
        return json.load(handle)


def wait_for(condition):
    end = time.monotonic() + WAIT_LIMIT
    while time.monotonic() < end:
        if os.path.exists(os.path.join(RECORD, condition)):
            return True
        time.sleep(0.01)
    return False


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def main():
    argv = sys.argv[1:]
    named = [argv[i + 1] if i + 1 < len(argv) else None for i, a in enumerate(argv) if a == "--model"]
    if named != [MODEL] or any(a.startswith("--model=") for a in argv):
        append(f"badargv {os.getpid()}")
        sys.exit(98)
    raw = sys.stdin.buffer.read()
    prompt = ""
    try:
        record = json.loads(raw.decode("utf-8").splitlines()[0])
        prompt = "".join(block["text"] for block in record["message"]["content"])
    except (ValueError, KeyError, IndexError, TypeError):
        pass
    found = re.search(r"@@(\d+)@@", prompt)
    if found is None:
        append(f"noindex {os.getpid()}")
        sys.exit(96)
    k = int(found.group(1))
    pid = os.getpid()
    try:
        os.close(os.open(os.path.join(RECORD, f"started-{k}"), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
    except FileExistsError:
        append(f"dup {k} {pid}")
    append(f"start {k} {pid}")
    ctl = control()
    if k in ctl.get("fail", []):
        sys.exit(7)
    wanted = ctl.get("hold", {}).get(str(k))
    if wanted is not None:
        condition = f"release-{k}" if wanted == "release" else f"started-{wanted.split('-', 1)[1]}"
        if not wait_for(condition):
            append(f"timeout {k} {pid}")
            sys.exit(94)
    text = f"r{k}"
    append(f"finish {k} {pid}")
    usage = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}
    model = MODEL
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": model, **permission_echo()})
    emit({"type": "stream_event", "session_id": "s", "event": {
        "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}})
    emit({"type": "assistant", "session_id": "s", "message": {
        "role": "assistant", "content": [{"type": "text", "text": text}], "usage": usage}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.0, "usage": usage, "stop_reason": "end_turn",
          "modelUsage": {model: {"contextWindow": 200000}}})


main()
