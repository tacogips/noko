"""Synthetic local Claude stream-json peer for the run progress process checks.

Installed as an executable by check.py, which replaces __RECORD__ with the
absolute record directory. It talks to nothing, reads no credential and never
opens the network. Each launch is the Nth start (counted in RECORD/count) and
follows RECORD/plan-N, or RECORD/plan-default when that file is absent. A plan
is one action per line.

  mark LABEL      write RECORD/mark-N-LABEL
  wait LABEL      wait for RECORD/go-N-LABEL, at most WAIT_LIMIT seconds
  sleep SECONDS   sleep
  delta TEXT      emit one text delta (typed Output evidence)
  think           emit one thinking delta (liveness, never progress)
  keep            emit one keep_alive frame (no event at all)
  effect          write RECORD/effect-N, the one counted side effect
  result TEXT     emit the terminal success receipt carrying TEXT
  refuse          emit a terminal receipt that stopped at the token limit
  partial         write half a frame, then exit without a receipt
  exit CODE       exit at once with CODE and no receipt
  hang SECONDS    emit a liveness frame every 0.2 s for SECONDS
  term MODE       MODE silent exits on SIGTERM with no receipt, MODE receipt
                  emits the terminal receipt "drained" first, MODE slow:S
                  marks term-N, sleeps S seconds, then emits the receipt

Records written beside the plan, all independent of the system under test:
  launches.log    one JSON line per start: n, pid, prompt digest, stdin lines
  exit-N          monotonic seconds at which this process left, when it could
  effect-N        the counted side effect, written only by the effect action
"""
import hashlib
import json
import os
import signal
import sys
import time

RECORD = "__RECORD__"
WAIT_LIMIT = 40.0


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
    text = os.read(fd, 16).decode() or "0"
    n = int(text) + 1
    os.lseek(fd, 0, 0)
    os.ftruncate(fd, 0)
    os.write(fd, str(n).encode())
    os.close(fd)
    return n


N = launch_number()


def touch(name, text=""):
    with open(path(name), "w") as handle:
        handle.write(text)


def note_exit():
    try:
        touch(f"exit-{N}", repr(time.monotonic()))
    except OSError:
        pass


def terminal(text):
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.0, "usage": {"input_tokens": 1, "output_tokens": 1}, "stop_reason": "end_turn"})


def on_term(mode):
    def handler(signum, frame):
        if mode.startswith("slow:"):
            touch(f"mark-{N}-term")
            time.sleep(float(mode[5:]))
        if mode != "silent":
            terminal("drained")
        note_exit()
        os._exit(0 if mode != "silent" else 143)
    return handler


def wait_for(label):
    end = time.monotonic() + WAIT_LIMIT
    while time.monotonic() < end:
        if os.path.exists(path(f"go-{N}-{label}")):
            return
        time.sleep(0.02)
    note_exit()
    os._exit(94)


def actions():
    plan = path(f"plan-{N}")
    if not os.path.exists(plan):
        plan = path("plan-default")
    with open(plan) as handle:
        return [line.rstrip("\n") for line in handle if line.strip()]


def main():
    raw = sys.stdin.buffer.read()
    lines = [x for x in raw.split(b"\n") if x]
    prompt = ""
    try:
        record = json.loads(lines[0].decode("utf-8"))
        prompt = "".join(block["text"] for block in record["message"]["content"])
    except (ValueError, KeyError, IndexError, TypeError):
        pass
    fd = os.open(path("launches.log"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(fd, (json.dumps({"n": N, "pid": os.getpid(), "stdin_lines": len(lines),
                              "t": time.monotonic(),
                              "prompt": hashlib.sha256(prompt.encode()).hexdigest()}) + "\n").encode())
    os.close(fd)
    signal.signal(signal.SIGTERM, on_term("silent"))
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": "m", **permission_echo()})
    for line in actions():
        verb, _, arg = line.partition(" ")
        if verb == "mark":
            touch(f"mark-{N}-{arg}")
        elif verb == "wait":
            wait_for(arg)
        elif verb == "sleep":
            time.sleep(float(arg))
        elif verb == "delta":
            emit({"type": "stream_event", "session_id": "s", "event": {
                "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": arg}}})
        elif verb == "think":
            emit({"type": "stream_event", "session_id": "s", "event": {
                "type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "."}}})
        elif verb == "keep":
            emit({"type": "keep_alive"})
        elif verb == "effect":
            touch(f"effect-{N}", repr(time.monotonic()))
        elif verb == "result":
            terminal(arg)
        elif verb == "refuse":
            emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": "",
                  "total_cost_usd": 0.0, "usage": {"input_tokens": 1, "output_tokens": 1},
                  "stop_reason": "max_tokens"})
        elif verb == "partial":
            sys.stdout.write('{"type":"stream_event","session_id":"s","ev')
            sys.stdout.flush()
            note_exit()
            os._exit(0)
        elif verb == "exit":
            note_exit()
            os._exit(int(arg))
        elif verb == "hang":
            end = time.monotonic() + float(arg)
            while time.monotonic() < end:
                emit({"type": "stream_event", "session_id": "s", "event": {
                    "type": "content_block_delta", "index": 0,
                    "delta": {"type": "thinking_delta", "thinking": "."}}})
                emit({"type": "keep_alive"})
                time.sleep(0.2)
        elif verb == "term":
            signal.signal(signal.SIGTERM, on_term(arg))
        else:
            note_exit()
            os._exit(97)
    note_exit()
    time.sleep(0.2)


if __name__ == "__main__":
    main()
