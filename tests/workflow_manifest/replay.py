"""Replay controls: python -B replay.py WORK_DIR

WORK_DIR holds `replay`, one `replay-MUTANT` per fault and the ITF traces of
the named Quint tests. The clean build accepts every trace and each mutant is
rejected by a state mismatch on its named field. The clean build is replayed
again after the mutants.
"""
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

work = Path(sys.argv[1])
CLEAN = ["successTest", "basenameTest", "usageTest", "readTest", "precedenceTest", "executionTest", "pairTest"]
MUTANTS = [("basename", "basenameTest", "why"), ("precedence", "precedenceTest", "why"),
           ("pin", "executionTest", "why"), ("switch", "executionTest", "stage"),
           ("output", "successTest", "out")]

faults = fault_controls.wanted("verify:workflow-manifest", fault_controls.defines(
    "MANIFEST_MUTANT", (row[0] for row in MUTANTS), "tests/workflow_manifest/replay"))



def replay(binary, name):
    trace = work / f"{name}.itf.json"
    if not trace.is_file() or trace.stat().st_size == 0:
        sys.exit(f"missing trace {trace.name}")
    done = subprocess.run([str(work / binary), str(trace)], text=True, capture_output=True, timeout=60)
    return done.returncode, done.stdout + done.stderr


def clean():
    for name in CLEAN:
        code, output = replay("replay", name)
        if code != 0:
            sys.exit(f"clean replay rejected {name} (exit {code})\n{output}")


clean()
for mutant, name, field in MUTANTS if faults else ():
    code, output = replay(f"replay-{mutant}", name)
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"mutant {mutant} must fail on {field} (exit {code})\n{output}")
if faults:
    clean()
print(f"replayed {len(CLEAN)} traces and rejected {len(MUTANTS) if faults else 0} mutants")
