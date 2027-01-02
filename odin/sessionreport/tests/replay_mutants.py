"""Replay controls for verify:session-reports.

Usage: python replay_mutants.py WORK_DIR

WORK_DIR holds `reports-replay` (clean), one `reports-replay-MUTANT` build per
targeted fault and the ITF traces written by `quint test`. The clean replay
must accept every trace. Each mutant must be rejected by its named trace with
a state mismatch on the named field. An edited expected value must be rejected
by the clean replay.
"""
import json
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import fault_controls  # noqa: E402

work = Path(sys.argv[1])

MUTANTS = [
    ("inclusive", "boundaryTest", "staleRow"),
    ("wrap", "saturationTest", "staleRow"),
    ("missingfresh", "missingAgeTest", "staleRow"),
    ("dropnull", "logsTest", "logs"),
    ("reversefilter", "orderedSuccessTest", "rows"),
    ("reorder", "orderedSuccessTest", "rows"),
    ("premature", "earlyTest", "published"),
    ("parkedrunning", "parkedTest", "sessionCode"),
    ("uncertaincompleted", "uncertainTest", "executionCode"),
]

faults = fault_controls.wanted("verify:session-reports", [
    *fault_controls.defines("REPORT_MUTANT", (row[0] for row in MUTANTS), "odin/sessionreport"),
    *fault_controls.defines("EVENTS_MUTANT", ("anyattempt",), "odin/sessionreport"),
])

CLEAN = [
    "orderedSuccessTest", "sessionTableTest", "executionTableTest", "parkedTest", "uncertainTest", "logsTest",
    "boundaryTest", "missingAgeTest", "saturationTest", "earlyTest", "refusalTest", "usageTest", "damagedTest",
]


def replay(binary, trace):
    result = subprocess.run([str(work / binary), str(trace)], text=True, capture_output=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


def accept_all():
    for name in CLEAN:
        trace = work / f"{name}.itf.json"
        if not trace.is_file() or trace.stat().st_size == 0:
            sys.exit(f"Missing trace {trace.name}")
        code, output = replay("reports-replay", trace)
        if code != 0:
            sys.exit(f"The clean replay must accept {trace.name} (exit {code})\n{output}")


accept_all()
print(f"Clean replay accepted {len(CLEAN)} traces")

for mutant, name, field in MUTANTS if faults else ():
    code, output = replay(f"reports-replay-{mutant}", work / f"{name}.itf.json")
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"The {mutant} mutant must be rejected on {field} (exit {code})\n{output}")
    print(f"Mutant {mutant} rejected")

if faults:
    accept_all()

trace = json.loads((work / "orderedSuccessTest.itf.json").read_text())
changed = [s for s in trace["states"] if s["inp"]["op"] == "publish"]
if len(changed) != 1:
    sys.exit("The success trace must publish once")
changed[0]["staged"] = False
mutated = work / "mutated-success.itf.json"
mutated.write_text(json.dumps(trace))
code, output = replay("reports-replay", mutated)
if code != 1 or "STATE_MISMATCH" not in output or "staged" not in output:
    sys.exit(f"The clean replay must reject a changed expected value (exit {code})\n{output}")
print("Changed expected value rejected")

# Stored log events have their own model, consumer and attempt identity control.
EVENT_TRACES = [
    "absenceTest", "duplicateTest", "overflowTest", "changedAttemptTest", "replacementTest", "mismatchTest",
    "driftTest", "releaseTest",
]
for name in EVENT_TRACES:
    trace = work / "events" / f"{name}.itf.json"
    if not trace.is_file() or trace.stat().st_size == 0:
        sys.exit(f"Missing trace {trace.name}")
    code, output = replay("events-replay", trace)
    if code != 0:
        sys.exit(f"The clean events replay must accept {trace.name} (exit {code})\n{output}")
print(f"Clean events replay accepted {len(EVENT_TRACES)} traces")

if faults:
    code, output = replay("events-replay-anyattempt", work / "events" / "changedAttemptTest.itf.json")
    if code != 1 or "STATE_MISMATCH" not in output or "second" not in output:
        sys.exit(f"The anyattempt mutant must be rejected on second (exit {code})\n{output}")
    print("Mutant anyattempt rejected")
