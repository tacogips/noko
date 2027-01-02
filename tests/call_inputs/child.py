"""Offline Claude stream child. The continuation value never enters the ledger."""
import json
import os
from pathlib import Path
import sys
import time


def main():
    record = Path(sys.argv[1])
    args = sys.argv[2:]
    models = record.parent / "home/.noko/nokoapp/models.conf"
    model = next(line.removeprefix("user=") for line in models.read_text().splitlines() if line.startswith("user="))
    mode = (record / "call-input-mode").read_text()
    secret = (record / "call-input-secret").read_text()
    request = json.loads(sys.stdin.buffer.read().splitlines()[0])
    prompt = "".join(item["text"] for item in request["message"]["content"])

    def exact(flag, value):
        return [args[i + 1:i + 2] for i, a in enumerate(args) if a == flag] == [[value]]

    resume = mode in ("resume", "wrong")
    ephemeral = mode in ("ordinary", "ordinary-run")
    effort = "--effort" not in args if mode == "ordinary-run" else exact("--effort", "medium")
    valid = (exact("--model", model) and effort
             and args.count("--no-session-persistence") == int(ephemeral)
             and not any(a.startswith("--resume=") for a in args)
             and (exact("--resume", secret) if resume else "--resume" not in args))
    entry = {"prompt": prompt, "mode": mode, "matched": valid, "resumeCount": args.count("--resume"),
             "pid": os.getpid()}
    fd = os.open(record / "ledger", os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (json.dumps(entry) + "\n").encode())
    finally:
        os.close(fd)
    if not valid:
        return 98
    if mode == "hold":
        time.sleep(30)
        return 99
    init = {"type": "system", "subtype": "init", "model": model}
    if "--permission-mode" in args:
        init["permissionMode"] = args[args.index("--permission-mode") + 1]
    result = {"type": "result", "subtype": "success", "is_error": False,
              "result": secret if mode == "reflect" else "answer", "stop_reason": "end_turn"}
    if mode != "missing":
        result["session_id"] = "unrelated-echo" if mode == "wrong" else secret
    for frame in (init, result):
        print(json.dumps(frame), flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
