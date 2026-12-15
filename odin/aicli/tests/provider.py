"""Offline stand-in for the `claude` executable, used only by check.py.

It performs no network access and reads no credential. The scenario is the last
component of its working directory (the --workdir of the case). Before it
answers it appends one JSON line describing what it was given (argv, the
complete environment, the working directory and the exact stdin bytes) to
$HOME/provider.log, so check.py can count launches and compare every input.
check.py copies this file with an absolute interpreter shebang, because the
child only has PATH=/usr/bin:/bin.
"""
import json
import os
import signal
import sys
import time

INIT = {"type": "system", "subtype": "init", "session_id": "sess-1", "model": "claude-test-1"}
USAGE = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def delta(kind, key, text):
    return {
        "type": "stream_event",
        "session_id": "sess-1",
        "event": {"type": "content_block_delta", "index": 0, "delta": {"type": kind, key: text}},
    }


def assistant(text):
    return {
        "type": "assistant",
        "session_id": "sess-1",
        "message": {"role": "assistant", "content": [{"type": "text", "text": text}], "usage": USAGE},
    }


def result(text, stop="end_turn"):
    frame = {
        "type": "result",
        "subtype": "success",
        "is_error": False,
        "session_id": "sess-1",
        "result": text,
        "total_cost_usd": 0.5,
        "usage": USAGE,
        "modelUsage": {"claude-test-1": {"contextWindow": 200000}},
    }
    if stop is not None:
        frame["stop_reason"] = stop
    return frame


def turn(text, stop="end_turn"):
    emit(INIT)
    emit(delta("thinking_delta", "thinking", "hm"))
    emit(delta("text_delta", "text", text))
    emit(assistant(text))
    emit(result(text, stop))


def sleep_forever():
    while True:
        time.sleep(0.1)


def main():
    name = os.path.basename(os.getcwd())
    raw = sys.stdin.buffer.read()
    record = {
        "pid": os.getpid(),
        "argv": sys.argv[1:],
        "env": dict(os.environ),
        "cwd": os.getcwd(),
        "stdin": raw.decode("utf-8", "surrogateescape"),
        "scenario": name,
    }
    log = os.path.join(os.environ.get("HOME", "/"), "provider.log")
    fd = os.open(log, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(fd, (json.dumps(record, ensure_ascii=True) + "\n").encode())
    os.close(fd)

    if name in ("ok", "model"):
        turn("Hello")
    elif name == "tricky":
        turn('α\nbeta  gamma "q" \\ end')
    elif name == "nostop":
        emit(INIT)
        emit(result("Zero", stop=None))
    elif name == "maxtokens":
        turn("Cut", stop="max_tokens")
    elif name == "blank":
        emit(INIT)
        emit(result("  "))
    elif name == "exit7":
        sys.exit(7)
    elif name == "stall":
        emit(INIT)
        sleep_forever()
    elif name == "ignore_term":
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
        emit(INIT)
        emit(delta("text_delta", "text", "Hel"))
        sleep_forever()
    elif name == "denytool":
        emit(INIT)
        emit(
            {
                "type": "assistant",
                "session_id": "sess-1",
                "message": {
                    "role": "assistant",
                    "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {}}],
                },
            }
        )
        sleep_forever()
    else:
        sys.exit(93)


main()
