"""Offline Claude stream-json fixture for the monitored prompt turn checks.

Installed by check.py as an executable named `claude`. No network, no
credential and nothing is read from HOME. __RECORD__ is replaced at install by
the absolute record directory.

Evidence under RECORD, written before any reply
  stdin-N      every byte received on stdin, read through EOF, of start N
  argv-N.json  the arguments of start N
  start-N      created exclusively, so N counts real process starts
  script.json  read only: the list of actions, one per start
    ok        a successful turn with reply "done-N"
    refuse    a definitive provider refusal (stop_reason "refusal")
    truncate  stop_reason "max_tokens"
    fail      exit 7 without a reply
    hold      one delta, then wait for the file release-N
  A start beyond the script exits 96, so an unexpected launch is visible.
"""
import json
import os
import sys
import time

RECORD = "__RECORD__"
REPLY_CANARY = "canary-reply-5e1f"
WAIT_LIMIT = 30.0


# The real CLI echoes its permission mode, and a tool level requires the echo.
def permission_echo():
    if "--permission-mode" not in sys.argv[:-1]:
        return {}
    return {"permissionMode": sys.argv[sys.argv.index("--permission-mode") + 1]}


def write_exclusive(name, data):
    fd = os.open(os.path.join(RECORD, name), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    os.write(fd, data)
    os.close(fd)


def claim_start():
    n = 1
    while True:
        try:
            write_exclusive(f"start-{n}", str(os.getpid()).encode())
            return n
        except FileExistsError:
            n += 1


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def opening(model, text):
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": model, **permission_echo()})
    emit({"type": "stream_event", "session_id": "s", "event": {
        "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}})


def closing(model, text, stop):
    usage = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}
    emit({"type": "assistant", "session_id": "s", "message": {
        "role": "assistant", "content": [{"type": "text", "text": text}], "usage": usage}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.0, "usage": usage, "stop_reason": stop,
          "modelUsage": {model: {"contextWindow": 200000}}})


def main():
    raw = sys.stdin.buffer.read()
    n = claim_start()
    write_exclusive(f"stdin-{n}", raw)
    write_exclusive(f"argv-{n}.json", json.dumps(sys.argv[1:]).encode())
    with open(os.path.join(RECORD, "script.json")) as handle:
        script = json.load(handle)
    if n > len(script):
        sys.exit(96)
    action = script[n - 1]
    argv = sys.argv[1:]
    model = argv[argv.index("--model") + 1] if "--model" in argv else "none"
    if action == "fail":
        sys.exit(7)
    text = f"done-{n}" if action in ("ok", "hold") else REPLY_CANARY
    opening(model, text)
    if action == "hold":
        end = time.monotonic() + WAIT_LIMIT
        while not os.path.exists(os.path.join(RECORD, f"release-{n}")):
            if time.monotonic() > end:
                sys.exit(94)
            time.sleep(0.01)
    closing(model, text, {"ok": "end_turn", "hold": "end_turn", "refuse": "refusal", "truncate": "max_tokens"}[action])


main()
