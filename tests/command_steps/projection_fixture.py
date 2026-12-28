"""Offline command fixture. Each invocation records its bytes before emitting."""
import hashlib
import json
import os
from pathlib import Path
import sys
import time


def main():
    log, mode, *args = sys.argv[1:]
    stdin = sys.stdin.buffer.read()
    item = json.loads(stdin) if mode == "tracked" else {}
    start = {"pid": os.getpid(), "mode": mode, "stdin": hashlib.sha256(stdin).hexdigest(), "item": item}
    with open(log, "a", encoding="utf-8") as output:
        output.write(json.dumps(start) + "\n")
    if mode == "sink":
        Path(args[0]).write_bytes(stdin)
        sys.stdout.buffer.write(stdin)
        return 0
    if mode == "tracked":
        Path(item["paths"][0]).write_bytes(b"observed")
        file, code = item["payload"], item.get("code", 0)
    elif mode == "secret":
        secret = os.environ["PROJECTION_TOKEN"]
        sys.stdout.write('{"s":"' + secret + ' ' + ('\\u%04x' % ord(secret[0])) + secret[1:] + '"}')
        return 0
    else:
        file, code = args
    sys.stdout.buffer.write(Path(file).read_bytes())
    sys.stdout.buffer.flush()
    if mode == "timeout":
        time.sleep(40)
    return int(code)


if __name__ == "__main__":
    sys.exit(main())
