"""Offline Claude stream-json fixture of the services gates.

tests/services_agent.py installs it behind owned.FIXTURE_PRELUDE with HOME set
to RECORD: it holds RECORD/fixture.lock and ends when RECORD/shutdown or
RECORD/closed appears. No network, credential or terminal. Every start appends
the received prompt and argv to RECORD/ledger before anything else. It reports
the model it was given by --model, and no other. RECORD/mode `hold` makes it
wait until RECORD/wake-PID appears.
"""
import json
import os
import sys
import time

RECORD = sys.argv[1]
HOLD_LIMIT = 30.0  # a held fixture never outlives a failed check by more than this


def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
    sys.stdout.flush()


def argument(argv, name):
    return argv[argv.index(name) + 1] if name in argv[:-1] else None


def main():
    argv = sys.argv[2:]
    record = json.loads(sys.stdin.buffer.read().decode("utf-8").splitlines()[0])
    prompt = "".join(block["text"] for block in record["message"]["content"])
    fd = os.open(os.path.join(RECORD, "ledger"), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    os.write(fd, (json.dumps({"prompt": prompt, "argv": argv, "pid": os.getpid()}) + "\n").encode())
    os.close(fd)
    model = argument(argv, "--model")
    if model is None:
        sys.exit(96)
    mode_path = os.path.join(RECORD, "mode")
    if os.path.exists(mode_path):
        with open(mode_path) as handle:
            held = handle.read() == "hold"
        if held:
            wake = os.path.join(RECORD, f"wake-{os.getpid()}")
            deadline = time.monotonic() + HOLD_LIMIT
            while not os.path.exists(wake):
                if time.monotonic() >= deadline:
                    sys.exit(94)
                time.sleep(0.02)
    # The real CLI echoes its permission mode, and a tool level requires the echo.
    mode = argument(argv, "--permission-mode")
    echo = {} if mode is None else {"permissionMode": mode}
    text = "answer"
    usage = {"input_tokens": 3, "cache_creation_input_tokens": 4, "cache_read_input_tokens": 5, "output_tokens": 2}
    emit({"type": "system", "subtype": "init", "session_id": "s", "model": model, **echo})
    emit({"type": "stream_event", "session_id": "s", "event": {
        "type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": text}}})
    emit({"type": "assistant", "session_id": "s", "message": {
        "role": "assistant", "content": [{"type": "text", "text": text}], "usage": usage}})
    emit({"type": "result", "subtype": "success", "is_error": False, "session_id": "s", "result": text,
          "total_cost_usd": 0.0, "usage": usage, "stop_reason": "end_turn",
          "modelUsage": {model: {"contextWindow": 200000}}})


main()
