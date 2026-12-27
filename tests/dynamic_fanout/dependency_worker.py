#!/usr/bin/env python3
"""Offline command fixture. Gate c and the first b on test-owned events."""
import json
import os
from pathlib import Path
import sys
import time

root = Path(sys.argv[1])
branch = json.load(sys.stdin)["id"]
pid = os.getpid()
with (root / "starts.log").open("a") as log:
    print(json.dumps({"branch": branch, "pid": pid}), file=log)
first = False
if branch == "b":
    try:
        with (root / "first-b").open("x"):
            first = True
    except FileExistsError:
        pass
if branch == "c" or first:
    end = time.monotonic() + 60
    while not (root / f"release-{branch}").exists():
        if time.monotonic() >= end:
            sys.exit(99)
        time.sleep(0.02)
if first:
    sys.exit(7)
print(branch)
