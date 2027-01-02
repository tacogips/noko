"""Replay controls for verify:graphql-session-views.

Usage: python replay_mutants.py WORK_DIR

WORK_DIR holds `views-replay` (clean), one `views-replay-MUTANT` build per
targeted fault and the ITF traces written by `quint test`. The clean replay
must accept every trace. Each mutant must be rejected by its named trace with
a state mismatch on the named field. A trace whose expected value is changed
must be rejected by the clean replay, so an expected value is never used as
the actual answer.
"""
import json
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import fault_controls  # noqa: E402

work = Path(sys.argv[1])

# mutant, trace, field the mismatch must name
MUTANTS = [
    ("subject", "foreignSubjectTest", "admitted"),
    ("identity", "foreignIdentityTest", "identified"),
    ("run", "changedTupleTest", "admitted"),
    ("operation", "foreignFieldTest", "admitted"),
    ("stale", "staleRefusalTest", "viewed"),
    ("secondread", "familySuccessTest", "readEnabled"),
    ("failsettle", "failedSettlementTest", "viewed"),
]

faults = fault_controls.wanted("verify:graphql-session-views", fault_controls.defines(
    "VIEWS_MUTANT", (row[0] for row in MUTANTS), "odin/sessionview"))

CLEAN = [
    "familySuccessTest", "resultSuccessTest", "progressSuccessTest", "foreignFieldTest", "foreignSubjectTest",
    "changedTupleTest", "mutationDeniedTest", "foreignIdentityTest", "skippedRootTest", "missingRefusalTest",
    "corruptRefusalTest", "mixedRefusalTest", "staleRefusalTest", "unmonitoredRefusalTest", "policyRefusalTest",
    "unsupportedRefusalTest", "limitRefusalTest", "ioRefusalTest", "failedSettlementTest", "interruptedGrantTest",
]


def replay(binary, trace):
    result = subprocess.run([str(work / binary), str(trace)], text=True, capture_output=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


for name in CLEAN:
    trace = work / f"{name}.itf.json"
    if not trace.is_file() or trace.stat().st_size == 0:
        sys.exit(f"Missing trace {trace.name}")
    code, output = replay("views-replay", trace)
    if code != 0:
        sys.exit(f"The clean replay must accept {trace.name} (exit {code})\n{output}")
print(f"Clean replay accepted {len(CLEAN)} traces")

for mutant, name, field in MUTANTS if faults else ():
    code, output = replay(f"views-replay-{mutant}", work / f"{name}.itf.json")
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"The {mutant} mutant must be rejected on {field} (exit {code})\n{output}")
    print(f"Mutant {mutant} rejected")

# The clean replay accepts every trace again after the mutant runs.
if faults:
    for name in ("familySuccessTest", "staleRefusalTest", "failedSettlementTest"):
        code, output = replay("views-replay", work / f"{name}.itf.json")
        if code != 0:
            sys.exit(f"The clean replay must accept {name} again (exit {code})\n{output}")

# An edited expected value must be rejected by the clean replay.
path = work / "familySuccessTest.itf.json"
trace = json.loads(path.read_text())
final = trace["states"][-1]
if final["viewed"] is not True:
    sys.exit("The success trace must end viewed")
final["viewed"] = False
mutated = work / "mutated-success.itf.json"
mutated.write_text(json.dumps(trace))
code, output = replay("views-replay", mutated)
if code != 1 or "STATE_MISMATCH" not in output or "viewed" not in output:
    sys.exit(f"The clean replay must reject a changed expected value (exit {code})\n{output}")
print("Changed expected value rejected")
