"""Stands where osascript stands in the cases of check.py.

usage: fake_osascript.py <case dir> <the reader's arguments>...

It records what it got, then does what <case dir>/mode.json says. The script is
never run by osascript: the mode "world" runs it in JavaScriptCore against
world.js.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time

JSC = "/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc"
LIMIT = 1800


def main():
    case = Path(sys.argv[1])
    mode = json.loads((case / "mode.json").read_text())
    record = {"argv": sys.argv[2:], "env": dict(os.environ), "pid": os.getpid()}

    def save(script):
        with (case / "records.jsonl").open("a") as out:
            out.write(json.dumps({**record, "script": script}) + "\n")

    kind = mode["kind"]
    if kind == "noread":
        save("")
        return 0
    script = sys.stdin.buffer.read().decode()
    save(script)
    if kind == "sleep":
        time.sleep(60)
        # Only a sleep that ran out gets here: what a signal ended leaves no file.
        (case / "slept.json").write_text(json.dumps({"pid": os.getpid()}))
        return 0
    if kind == "huge":
        block = b"x" * 65536
        for _ in range(48):
            os.write(1, block)
        return 0
    if kind == "text":
        sys.stderr.write(mode.get("stderr", ""))
        sys.stdout.write(mode["text"])
        return mode.get("code", 0)
    here = Path(__file__).resolve().parent
    program = case / f"program-{os.getpid()}.js"
    program.write_text("const world = " + json.dumps(mode["world"]) + ";\n" + (here / "world.js").read_text()
                       + "\nprint((0, eval)(" + json.dumps(script) + "));\n")
    done = subprocess.run([JSC, str(program)], capture_output=True, timeout=LIMIT)
    with (case / "events.log").open("ab") as out:
        out.write(done.stderr + (done.stdout if done.returncode else b""))
    if done.returncode:
        return 1
    os.write(1, done.stdout)
    return 0


if __name__ == "__main__":
    sys.exit(main())
