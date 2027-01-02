"""Real offline worker for both the command and the plugin."""
import json
import os
from pathlib import Path
import sys
import time

root = Path(sys.argv[1])
route = sys.argv[2]
if route == "plugin":
    root = Path(os.environ["NOKO_PLUGIN_STATE_DIR"])
batch = json.load(sys.stdin)
assert isinstance(batch, list) and len(batch) == 1
identity = batch[0]["id"]
assert identity == {"command": "z", "plugin": "a"}[route]
generation = 1
while True:
    try:
        with (root / f"start-{route}-{generation}").open("x") as stream:
            json.dump({"pid": os.getpid(), "input": batch}, stream)
        break
    except FileExistsError:
        generation += 1
limit = time.monotonic() + 45
while not (root / f"release-{route}-{generation}").exists():
    if time.monotonic() >= limit:
        sys.exit(98)
    time.sleep(0.02)
if route == "command" and generation == 1 and (root / "fail-first").exists():
    sys.exit(7)
print(json.dumps({"ids": [] if (root / f"empty-{route}").exists() else [identity]},
                 separators=(",", ":")), end="")
