"""Replay controls for verify:session-activity.

Usage: python replay_mutants.py WORK_DIR

WORK_DIR holds `activity-replay` (clean), one `activity-replay-MUTANT` build
per targeted fault and the ITF traces written by `quint test`. The clean replay
must accept every trace. Each mutant must be rejected by its named trace with a
state mismatch on the named field. A changed expected value must be rejected by
the clean replay.
"""
import json
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

work = Path(sys.argv[1])

# mutant, trace, field the mismatch must name
MUTANTS = [
    ("lastarrival", "arrivalOrderTest", "pending"),
    ("strict", "activeBoundaryTest", "activity"),
    ("future", "futureEventTest", "age"),
    ("zero", "zeroEventTest", "pending"),
    ("premature", "uncommittedTest", "snapshot"),
    ("stale", "staleHealthTest", "result"),
    ("grant", "foreignGrantTest", "admitted"),
]
faults = fault_controls.wanted("verify:session-activity", fault_controls.defines(
    "ACTIVITY_MUTANT", (row[0] for row in MUTANTS), "odin/sessionview/activityreplay"))

CLEAN = [
    "arrivalOrderTest", "activeBoundaryTest", "quietBoundaryTest", "stalledTest", "futureEventTest", "zeroEventTest",
    "rejectedEventTest", "missingClockTest", "uncommittedTest", "reopenDropsPendingTest", "staleProgressTest",
    "staleHealthTest", "foreignGrantTest", "foreignArgumentTest", "revokedTest", "failedProjectionTest",
]


def replay(binary, trace):
    result = subprocess.run([str(work / binary), str(trace)], text=True, capture_output=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


for name in CLEAN:
    trace = work / f"{name}.itf.json"
    if not trace.is_file() or trace.stat().st_size == 0:
        sys.exit(f"Missing trace {trace.name}")
    code, output = replay("activity-replay", trace)
    if code != 0:
        sys.exit(f"The clean replay must accept {trace.name} (exit {code})\n{output}")
print(f"Clean replay accepted {len(CLEAN)} traces")

for mutant, name, field in MUTANTS if faults else ():
    code, output = replay(f"activity-replay-{mutant}", work / f"{name}.itf.json")
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"The {mutant} mutant must be rejected on {field} (exit {code})\n{output}")
    print(f"Mutant {mutant} rejected")

path = work / "activeBoundaryTest.itf.json"
trace = json.loads(path.read_text())
final = trace["states"][-1]["st"]
if final["activity"] != {"#bigint": "1"}:
    sys.exit(f"The boundary trace must end active: {final['activity']}")
final["activity"] = {"#bigint": "2"}
mutated = work / "mutated-boundary.itf.json"
mutated.write_text(json.dumps(trace))
code, output = replay("activity-replay", mutated)
if code != 1 or "STATE_MISMATCH" not in output or "activity" not in output:
    sys.exit(f"The clean replay must reject a changed expected value (exit {code})\n{output}")
print("Changed expected value rejected")
