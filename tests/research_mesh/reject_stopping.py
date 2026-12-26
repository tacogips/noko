#!/usr/bin/env python3
"""usage: reject_stopping.py REPLAY TRACE OUT

Negative control of the meshrun replay. OUT is TRACE with the stop signal of its
last stopped state cleared. REPLAY must reject exactly that field.
"""
import json
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[1]))
import verdicts  # noqa: E402


def main():
    replay, trace, out = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
    data = json.loads(trace.read_text())
    stopped = [state for state in data["states"] if state["stopping"] is True]
    if not stopped:
        raise verdicts.Rejected(f"{trace} never stops")
    stopped[-1]["stopping"] = False
    out.write_text(json.dumps(data))
    done = subprocess.run([replay, str(out)], capture_output=True, text=True, timeout=1800)
    verdicts.replay_rejected(done.returncode, done.stdout + done.stderr, out, "stopping")
    print("rejected a stale stop signal")


main()
