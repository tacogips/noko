"""Local fixture with one append-only start marker per process."""
import json
import os
from pathlib import Path
import sys
import time


def main():
    log, action = sys.argv[1:]
    data = sys.stdin.buffer.read()
    item = json.loads(data)
    with open(log, "a", encoding="utf-8") as output:
        output.write(json.dumps({"pid": os.getpid(), "item": item}) + "\n")
    if action in ("changes", "reverse"):
        folder = Path(item["paths"][0])
        (folder / "add").write_bytes(b"new")
        (folder / "edit").write_bytes(b"new")
        (folder / "remove").unlink()
        if item.get("wait"):
            release = Path(log).parent / "release"
            end = time.monotonic() + 20
            while not release.exists() and time.monotonic() < end:
                time.sleep(0.01)
            if not release.exists():
                return 8
    elif action == "many":
        folder = Path(item["paths"][0])
        for i in range(40):
            (folder / f"entry-{i:03d}").write_bytes(str(i).encode())
    elif action == "link":
        Path(item["paths"][0]).unlink()
        Path(item["paths"][0]).symlink_to("inside")
    elif action == "retry":
        path = Path(item["paths"][0])
        if path.read_bytes() == b"old":
            path.write_bytes(b"first")
            return 7
        path.write_bytes(b"second")
    elif action in ("sleep", "timeout"):
        Path(item["paths"][0]).write_bytes(b"new")
        time.sleep(40)
    elif action in ("failure", "accepted"):
        Path(item["paths"][0]).write_bytes(b"new")
        return 7
    print("legacy text")
    return 0


if __name__ == "__main__":
    sys.exit(main())
