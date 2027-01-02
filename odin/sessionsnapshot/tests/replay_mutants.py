"""Replay controls for verify:graphql-session-snapshot.

Usage: python replay_mutants.py WORK_DIR

WORK_DIR holds `snapshot-replay` (clean), `snapshot-replay-id`,
`snapshot-replay-cancel` and the ITF traces written by `quint test`. The clean
replay must accept every trace before and after the mutant runs. Each mutant
must be rejected by its witness with a state mismatch on the named field.
"""
import json
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import fault_controls  # noqa: E402

work = Path(sys.argv[1])

MUTANTS = [("id", "foreignIdTest", "admitted"), ("cancel", "cancelledTest", "status")]

faults = fault_controls.wanted("verify:graphql-session-snapshot", fault_controls.defines(
    "SNAPSHOT_MUTANT", (row[0] for row in MUTANTS), "odin/sessionsnapshot"))

CLEAN = [
    "successTest", "pendingTest", "cancelledTest", "failureCauseTest", "missingTest", "storeErrorTest",
    "wrongReturnedIdTest", "projectionFailureTest", "lateSettlementTest", "interruptedTest", "skippedTest",
    "foreignIdTest", "foreignSubjectTest", "wrongOwnerTest", "wrongRootTest", "wrongGrantTest", "mutationTest",
    "foreignFieldTest", "extraArgumentTest", "untypedArgumentTest", "foreignIdentityTest",
]


def replay(binary, trace):
    result = subprocess.run([str(work / binary), str(trace)], text=True, capture_output=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


def accept_all(stage):
    for name in CLEAN:
        trace = work / f"{name}.itf.json"
        if not trace.is_file() or trace.stat().st_size == 0:
            sys.exit(f"Missing trace {trace.name}")
        code, output = replay("snapshot-replay", trace)
        if code != 0:
            sys.exit(f"{stage}: the clean replay must accept {trace.name} (exit {code})\n{output}")
    print(f"{stage}: clean replay accepted {len(CLEAN)} traces")


accept_all("before")
for mutant, name, field in MUTANTS if faults else ():
    code, output = replay(f"snapshot-replay-{mutant}", work / f"{name}.itf.json")
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"The {mutant} mutant must be rejected on {field} (exit {code})\n{output}")
    print(f"Mutant {mutant} rejected")
if faults:
    accept_all("after")

# An edited expected value must be rejected, so it is never used as the answer.
trace = json.loads((work / "successTest.itf.json").read_text())
final = trace["states"][-1]
if final["published"] is not True:
    sys.exit("The success trace must end published")
final["published"] = False
mutated = work / "mutated-success.itf.json"
mutated.write_text(json.dumps(trace))
code, output = replay("snapshot-replay", mutated)
if code != 1 or "STATE_MISMATCH" not in output or "published" not in output:
    sys.exit(f"The clean replay must reject a changed expected value (exit {code})\n{output}")
print("Changed expected value rejected")
