"""Replay controls for verify:graphql-session-mutations.

Usage: python -I replay_controls.py REPLAY_BINARY TRACE_DIR

The production replay must accept every directed witness. A copy of the stale
trace with a changed expected acceptance must fail at that step, and the
original must still pass afterwards.
"""
import json
import subprocess
import sys
from pathlib import Path

replay_binary, traces = sys.argv[1], Path(sys.argv[2])

WITNESSES = [
    "stopTest", "resumeTest", "resumeFailedWorkflowTest", "continueEmptyTest", "answerTrueTest", "answerFalseTest",
    "terminalReplayTest", "finishedAnswerTest", "cancelledResumeTest", "staleTest", "wrongGrantTest",
    "duplicateTest", "expiryTest", "expiredBeforeReadTest", "failedConfirmationTest", "unadmittedTest",
    "unconfirmedStopTest", "invalidRequestTest", "missingStopTest", "damagedStopTest", "retiredTest",
]


def replay(*paths):
    result = subprocess.run([replay_binary, *map(str, paths)], text=True, capture_output=True, timeout=120)
    return result.returncode, result.stdout + result.stderr


paths = [traces / f"{name}.itf.json" for name in WITNESSES]
for path in paths:
    if not path.is_file() or path.stat().st_size == 0:
        sys.exit(f"Missing trace {path.name}")
code, output = replay(*paths)
if code != 0:
    sys.exit(f"The replay must accept every witness (exit {code})\n{output}")
print(f"Replay accepted {len(paths)} witnesses")

original = traces / "staleTest.itf.json"
trace = json.loads(original.read_text())
final = trace["states"][-1]["st"]
if final["accepted"] is not False:
    sys.exit("The stale trace must end refused")
final["accepted"] = True
changed = traces / "changed-stale.itf.json"
changed.write_text(json.dumps(trace))
code, output = replay(changed)
if code != 1 or "STATE_MISMATCH" not in output or "accepted" not in output:
    sys.exit(f"The changed expected acceptance must be rejected (exit {code})\n{output}")
code, output = replay(original)
if code != 0:
    sys.exit(f"The original stale trace must still pass (exit {code})\n{output}")
print("Changed expected acceptance rejected and the original passes")
