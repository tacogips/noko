"""Offline Claude stream-json fixture for the direct run and workflow call checks.

No network, credential or terminal. Nothing is read from HOME. Every start
appends the received prompt and argv to RECORD/ledger before anything else.
RECORD/mode selects `hold` (sleep until killed).
"""
import json
import os
import sys
import time

RECORD = sys.argv[1]
MODEL = "claude-sonnet-5-6"


# The real CLI echoes its permission mode, and a tool level requires the echo.
def permission_echo():
    if "--permission-mode" not in sys.argv[:-1]:
        return {}
    return {"permissionMode": sys.argv[sys.argv.index("--permission-mode") + 1]}


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def main():
    argv = sys.argv[2:]
    record = json.loads(sys.stdin.buffer.read().decode("utf-8").splitlines()[0])
    prompt = "".join(block["text"] for block in record["message"]["content"])
    fd = os.open(os.path.join(RECORD, "ledger"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(fd, (json.dumps({"prompt": prompt, "argv": argv, "pid": os.getpid()}) + "\n").encode())
    os.close(fd)
    mode_path = os.path.join(RECORD, "mode")
    if os.path.exists(mode_path):
        with open(mode_path) as handle:
            if handle.read() == "hold":
                time.sleep(30)
                sys.exit(94)
    text = "answer"
    usage = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": MODEL, **permission_echo()})
    emit({"type": "stream_event", "session_id": "s", "event": {
        "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}})
    emit({"type": "assistant", "session_id": "s", "message": {
        "role": "assistant", "content": [{"type": "text", "text": text}], "usage": usage}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.0, "usage": usage, "stop_reason": "end_turn",
          "modelUsage": {MODEL: {"contextWindow": 200000}}})


main()
