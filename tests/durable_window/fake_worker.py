"""Offline Claude stream-json fixture for the durable window CLI checks.

Installed as an executable named `claude` by cli_common.Case. No network, no
credential, no terminal and nothing is read from HOME. __RECORD__ is replaced
at install by the absolute record directory.

Prompt kinds
  worker  the prompt carries the operand token `@@K@@` (K is the operand index)
  join    non-empty prompt without token. The whole prompt is the join input.
          By default it is echoed back, so the sink of an agent join equals the
          exact bytes the join received. An echo only fits while the prompt is
          within one agent reply (4096 bytes). With "join_reply":"digest" the
          reply is "J" plus the sha256 hex of the exact prompt bytes, a bounded
          reply that an independent hash of the captured prompt checks.

Evidence under RECORD, never inferred from time
  ledger.log    one line per event, appended atomically with O_APPEND
                  start K PID     right after the prompt was read
                  finish K PID    right before the reply is written
                  join PID        a join prompt was read
                  dup K PID       a second start of K (a forbidden repeat)
                  noindex PID     a prompt without token that is not a join
  started-K     created exclusively at start of worker K, before any prompt
                write. It only detects a repeated start
  published-K   created after the complete start line of K is in the ledger.
                The "start-J" barrier waits for published-J
  finished-K    created right after the finish line of K
  prompt-K      exact prompt bytes of worker K
  prompt-join   exact prompt bytes of the join
  control.json  optional, read after the start line
    {"hold": {"K": "start-J" | "finish-J" | "release"},
     "fail": [K, ...],              exit 7 right after start, no reply
     "reply": {"K": "text", ...},   reply text, default rK
     "join_hold": "release",        hold the join until release-join exists
     "join_reply": "echo"|"digest"} join reply, default echo
  A held child waits until the named file exists. The wait is bounded only so
  that a broken run cannot hang. It proves nothing about concurrency.
"""
import hashlib
import json
import os
import re
import sys
import time

RECORD = "__RECORD__"
WAIT_LIMIT = 45.0
EXIT_FAIL = 7
EXIT_TIMEOUT = 94
EXIT_NOINDEX = 96
POLL_SECONDS = 0.01


# The real CLI echoes its permission mode, and a tool level requires the echo.
def permission_echo():
    if "--permission-mode" not in sys.argv[:-1]:
        return {}
    return {"permissionMode": sys.argv[sys.argv.index("--permission-mode") + 1]}


def append(line):
    fd = os.open(os.path.join(RECORD, "ledger.log"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    data = (line + "\n").encode()
    written = os.write(fd, data)
    os.close(fd)
    if written != len(data):
        raise OSError("incomplete ledger append")


def touch_exclusive(name):
    try:
        os.close(os.open(os.path.join(RECORD, name), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600))
        return True
    except FileExistsError:
        return False


def control():
    path = os.path.join(RECORD, "control.json")
    if not os.path.exists(path):
        return {}
    with open(path) as handle:
        return json.load(handle)


def wait_for(name):
    end = time.monotonic() + WAIT_LIMIT
    while time.monotonic() < end:
        if os.path.exists(os.path.join(RECORD, name)):
            return True
        time.sleep(POLL_SECONDS)
    return False


def condition_file(wanted, k):
    if wanted == "release":
        return f"release-{k}"
    kind, _, other = wanted.partition("-")
    if kind == "start":
        return f"published-{other}"
    if kind == "finish":
        return f"finished-{other}"
    return f"release-{k}"


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def answer(text):
    usage = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}
    model = "claude-sonnet-5-6"
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": model, **permission_echo()})
    emit({"type": "stream_event", "session_id": "s", "event": {
        "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}})
    emit({"type": "assistant", "session_id": "s", "message": {
        "role": "assistant", "content": [{"type": "text", "text": text}], "usage": usage}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.0, "usage": usage, "stop_reason": "end_turn",
          "modelUsage": {model: {"contextWindow": 200000}}})


def write_bytes(name, data):
    fd = os.open(os.path.join(RECORD, name), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.write(fd, data)
    os.close(fd)


def main():
    raw = sys.stdin.buffer.read()
    prompt = ""
    try:
        record = json.loads(raw.decode("utf-8").splitlines()[0])
        prompt = "".join(block["text"] for block in record["message"]["content"])
    except (ValueError, KeyError, IndexError, TypeError):
        pass
    pid = os.getpid()
    found = re.search(r"@@(\d+)@@", prompt)
    ctl = control()
    if found is None:
        if not prompt:
            append(f"noindex {pid}")
            sys.exit(EXIT_NOINDEX)
        write_bytes("prompt-join", prompt.encode("utf-8"))
        append(f"join {pid}")
        if ctl.get("join_hold") == "release" and not wait_for("release-join"):
            append(f"timeout join {pid}")
            sys.exit(EXIT_TIMEOUT)
        if ctl.get("join_reply") == "digest":
            answer("J" + hashlib.sha256(prompt.encode("utf-8")).hexdigest())
        else:
            answer(prompt)
        return
    k = int(found.group(1))
    if not touch_exclusive(f"started-{k}"):
        append(f"dup {k} {pid}")
    else:
        write_bytes(f"prompt-{k}", prompt.encode("utf-8"))
    append(f"start {k} {pid}")
    # Published only now, so a peer released by "start-K" finds the ledger line.
    touch_exclusive(f"published-{k}")
    if k in ctl.get("fail", []):
        sys.exit(EXIT_FAIL)
    wanted = ctl.get("hold", {}).get(str(k))
    if wanted is not None and not wait_for(condition_file(wanted, k)):
        append(f"timeout {k} {pid}")
        sys.exit(EXIT_TIMEOUT)
    text = ctl.get("reply", {}).get(str(k), f"r{k}")
    # Ledger line first, so a peer that waits for finished-K appends its own
    # finish line strictly after this one.
    append(f"finish {k} {pid}")
    touch_exclusive(f"finished-{k}")
    answer(text)


main()
