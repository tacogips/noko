"""Offline, scripted stand-in for the `claude` executable (flowrun checks only).

It performs no network access and reads no credential. What it does is decided
by $HOME/script.json, a list of rules matched by the exact prompt text it
receives on stdin:

    {"rules": [{"prompt": "ask", "action": "reply", "text": "green"}, ...],
     "default": {"action": "exit", "code": 93}}

Before acting it appends one JSON line to $HOME/launches.log (argv, the
complete environment, cwd, the exact stdin bytes, its pid) so check.py can
count launches and compare every input independently of the code under test.

Actions
  reply        answer with `text` (optional `stop`: null for no stop evidence)
  error_result emit an explicit failed result after initialization
  exit         exit with `code` without a protocol frame
  garbage      print a line that is not JSON, then exit 0
  tool         request a tool, then wait
  raw_reply    answer with the bytes of hex string `hex` as the result text
  hold_pipes   like stall, but a grandchild keeps the output pipes open
  stall        initialize, then wait forever (SIGTERM ends it)
  ignore_term  like stall, but SIGTERM is ignored (SIGKILL is needed)
  gate         write launch-KEY, wait for release-KEY in $HOME, then reply `text`
  gate_exit    like gate, but exit with `code` instead of replying

A fixture that is told to stop writes terminated-KEY (KEY defaults to the
pid). check.py copies this file with an absolute interpreter shebang because
the child only has PATH=/usr/bin:/bin.
"""
import json
import os
import signal
import subprocess
import sys
import time

INIT = {"type": "system", "subtype": "init", "session_id": "sess-1", "model": "claude-test-1"}
# The real CLI echoes its permission mode, and a tool level requires the echo.
if "--permission-mode" in sys.argv[:-1]:
    INIT["permissionMode"] = sys.argv[sys.argv.index("--permission-mode") + 1]
USAGE = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}
HOME = os.environ.get("HOME", "/")
WAIT_LIMIT = 40.0  # a fixture never outlives a failed check by more than this


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def delta(text):
    return {
        "type": "stream_event",
        "session_id": "sess-1",
        "event": {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}},
    }


def assistant(text):
    return {
        "type": "assistant",
        "session_id": "sess-1",
        "message": {"role": "assistant", "content": [{"type": "text", "text": text}], "usage": USAGE},
    }


def result(text, stop):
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


def reply(text, stop="end_turn"):
    emit(INIT)
    emit(delta(text))
    emit(assistant(text))
    emit(result(text, stop))


def touch(name, data=""):
    with open(os.path.join(HOME, name), "w") as handle:
        handle.write(data)


def prompt_of(raw):
    """The user text of the one stdin record, joined over its text blocks."""
    try:
        record = json.loads(raw.decode("utf-8").splitlines()[0])
        blocks = record["message"]["content"]
        return "".join(block["text"] for block in blocks)
    except (ValueError, KeyError, IndexError, TypeError, UnicodeDecodeError):
        return None


def wait_for(path):
    end = time.monotonic() + WAIT_LIMIT
    while time.monotonic() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.02)
    return False


def main():
    raw = sys.stdin.buffer.read()
    prompt = prompt_of(raw)
    with open(os.path.join(HOME, "script.json")) as handle:
        script = json.load(handle)
    rule = script.get("default", {"action": "exit", "code": 93})
    for candidate in script.get("rules", []):
        if candidate.get("prompt") == prompt:
            rule = candidate
            break
    key = str(rule.get("key", os.getpid()))

    def on_term(signum, frame):
        touch(f"terminated-{key}", str(signum))
        os._exit(143)

    if rule["action"] != "ignore_term":
        signal.signal(signal.SIGTERM, on_term)
    record = {
        "pid": os.getpid(),
        "argv": sys.argv[1:],
        "env": dict(os.environ),
        "cwd": os.getcwd(),
        "stdin": raw.decode("utf-8", "surrogateescape"),
        "prompt": prompt,
    }
    fd = os.open(os.path.join(HOME, "launches.log"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(fd, (json.dumps(record, ensure_ascii=True) + "\n").encode())
    os.close(fd)

    action = rule["action"]
    if action == "reply":
        reply(rule["text"], rule.get("stop", "end_turn"))
    elif action == "raw_reply":
        # A result frame whose text is the given hex bytes, inserted unvalidated.
        frame = json.dumps(result("@@", "end_turn"), separators=(",", ":"))
        head, tail = frame.split("@@")
        emit(INIT)
        sys.stdout.buffer.write(head.encode() + bytes.fromhex(rule["hex"]) + tail.encode() + b"\n")
        sys.stdout.flush()
    elif action == "hold_pipes":
        # A grandchild in the same group keeps this process's stdout and stderr open.
        emit(INIT)
        child = subprocess.Popen([sys.executable, "-c", f"import time; time.sleep({int(WAIT_LIMIT)})"])
        touch(f"grandchild-{key}", str(child.pid))
        touch(f"launch-{key}", str(os.getpid()))
        time.sleep(WAIT_LIMIT)
    elif action == "error_result":
        emit(INIT)
        emit(dict(result(rule.get("text", "fixture error"), None),
                  subtype="error_during_execution", is_error=True))
    elif action == "exit":
        sys.exit(int(rule.get("code", 7)))
    elif action == "garbage":
        sys.stdout.write("this is not a protocol frame\n")
        sys.stdout.flush()
    elif action == "tool":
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
        time.sleep(WAIT_LIMIT)
    elif action == "permission":
        emit(INIT)
        emit({"type": "control_request", "request_id": "p1",
              "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {}}})
        time.sleep(WAIT_LIMIT)
    elif action == "tool_exit":
        emit(INIT)
        emit({"type": "assistant", "session_id": "sess-1",
              "message": {"role": "assistant",
                          "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {}}]}})
        sys.exit(int(rule.get("code", 7)))
    elif action in ("stall", "ignore_term"):
        if action == "ignore_term":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        emit(INIT)
        touch(f"launch-{key}", str(os.getpid()))
        time.sleep(WAIT_LIMIT)
    elif action in ("gate", "gate_exit"):
        touch(f"launch-{key}", str(os.getpid()))
        if not wait_for(os.path.join(HOME, f"release-{key}")):
            sys.exit(94)
        if action == "gate_exit":
            sys.exit(int(rule.get("code", 7)))
        reply(rule["text"])
    else:
        sys.exit(95)


main()
