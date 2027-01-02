"""Synthetic local Claude stream-json peer for the monitored usage cases.

check.py installs it as an executable and replaces __RECORD__ with the private
record directory. It opens no network and reads no credential. Launch N follows
RECORD/plan-N, or RECORD/plan-default. One action per line.

  cost VALUE     total_cost_usd of the terminal report: a JSON number, null or absent
  mark LABEL     write RECORD/mark-N-LABEL
  delta TEXT     one text delta
  think          one thinking delta
  hang SECONDS   liveness frames for SECONDS
  effect         write RECORD/effect-N
  result TEXT    terminal success report
  term silent    exit on SIGTERM with no report
"""
import json
import os
import signal
import sys
import time

RECORD = "__RECORD__"
COST = "absent"


# The real CLI echoes its permission mode, and a tool level requires the echo.
def permission_echo():
    if "--permission-mode" not in sys.argv[:-1]:
        return {}
    return {"permissionMode": sys.argv[sys.argv.index("--permission-mode") + 1]}


def path(name):
    return os.path.join(RECORD, name)


def emit(obj):
    sys.stdout.write(json.dumps(obj, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def launch_number():
    fd = os.open(path("count"), os.O_RDWR | os.O_CREAT, 0o600)
    n = int(os.read(fd, 16).decode() or "0") + 1
    os.lseek(fd, 0, 0)
    os.ftruncate(fd, 0)
    os.write(fd, str(n).encode())
    os.close(fd)
    return n


N = launch_number()


def touch(name):
    with open(path(name), "w") as handle:
        handle.write(str(os.getpid()))


def think():
    emit({"type": "stream_event", "session_id": "s", "event": {
        "type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "."}}})


def terminal(text):
    frame = {"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
             "usage": {"input_tokens": 1, "output_tokens": 1}, "stop_reason": "end_turn"}
    if COST != "absent":
        frame["total_cost_usd"] = json.loads(COST)
    emit(frame)


def main():
    global COST
    sys.stdin.buffer.read()
    touch(f"launch-{N}")
    plan = path(f"plan-{N}")
    if not os.path.exists(plan):
        plan = path("plan-default")
    with open(plan) as handle:
        actions = [line.rstrip("\n") for line in handle if line.strip()]
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": "m", **permission_echo()})
    for line in actions:
        verb, _, arg = line.partition(" ")
        if verb == "cost":
            COST = arg
        elif verb == "mark":
            touch(f"mark-{N}-{arg}")
        elif verb == "delta":
            emit({"type": "stream_event", "session_id": "s", "event": {
                "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": arg}}})
        elif verb == "think":
            think()
        elif verb == "hang":
            end = time.monotonic() + float(arg)
            while time.monotonic() < end:
                think()
                emit({"type": "keep_alive"})
                time.sleep(0.2)
        elif verb == "effect":
            touch(f"effect-{N}")
        elif verb == "result":
            terminal(arg)
        elif verb == "term" and arg == "silent":
            signal.signal(signal.SIGTERM, lambda *_: os._exit(143))
        else:
            os._exit(97)
    time.sleep(0.2)


if __name__ == "__main__":
    main()
