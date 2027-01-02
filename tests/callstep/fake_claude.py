"""Offline Claude stream-json fixture for the catalog step call checks.

No network, credential or terminal. The sibling fixture configuration defines
the expected model. Accepted launches record the prompt in RECORD/ledger.
RECORD/mode selects `hold` (sleep until killed) or `fail` (exit 7).
"""
import json
import os
from pathlib import Path
import sys
import time

RECORD = sys.argv[1]


def configured_model():
    path = Path(RECORD).parent / "home/.noko/nokoapp/models.conf"
    try:
        header, revision, route, user, end = path.read_bytes().decode("ascii").split("\n")
    except (OSError, ValueError):
        return None
    if header != "format=noko-models-1" or route != "route=claude-code" or end:
        return None
    key, _, number = revision.partition("=")
    if (key != "revision" or not number.isdecimal() or number.startswith("0")
            or len(number) > 19 or int(number) > 2**63 - 1):
        return None
    key, _, value = user.partition("=")
    if key == "user" and 1 <= len(value) <= 256 and not value.startswith("-") and all("!" <= ch <= "~" for ch in value):
        return value
    return None


def exact_option(argv, flag, value):
    operands = [argv[i + 1:i + 2] for i, arg in enumerate(argv) if arg == flag]
    return operands == [[value]] and not any(arg.startswith(flag + "=") for arg in argv)


# The real CLI echoes its permission mode, and a tool level requires the echo.
def permission_echo():
    if "--permission-mode" not in sys.argv[:-1]:
        return {}
    return {"permissionMode": sys.argv[sys.argv.index("--permission-mode") + 1]}


def append(entry):
    fd = os.open(os.path.join(RECORD, "ledger"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(fd, (json.dumps(entry) + "\n").encode())
    os.close(fd)


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def main():
    argv = sys.argv[2:]
    model = configured_model()
    if model is None or not exact_option(argv, "--model", model) or not exact_option(argv, "--effort", "medium"):
        append({"bad_argv": argv})
        sys.exit(98)
    record = json.loads(sys.stdin.buffer.read().decode("utf-8").splitlines()[0])
    prompt = "".join(block["text"] for block in record["message"]["content"])
    append({"prompt": prompt, "pid": os.getpid()})
    mode_path = os.path.join(RECORD, "mode")
    mode = ""
    if os.path.exists(mode_path):
        with open(mode_path) as handle:
            mode = handle.read()
    if mode == "fail":
        sys.exit(7)
    if mode == "hold":
        time.sleep(30)
        sys.exit(94)
    text = "answer"
    usage = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": model, **permission_echo()})
    emit({"type": "stream_event", "session_id": "s", "event": {
        "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}})
    emit({"type": "assistant", "session_id": "s", "message": {
        "role": "assistant", "content": [{"type": "text", "text": text}], "usage": usage}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.0, "usage": usage, "stop_reason": "end_turn",
          "modelUsage": {model: {"contextWindow": 200000}}})


main()
