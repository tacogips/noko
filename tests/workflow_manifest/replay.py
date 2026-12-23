"""Replay controls: python -B replay.py WORK_DIR

WORK_DIR holds `replay`, one `replay-MUTANT` per fault and the ITF traces of
the named Quint tests. The clean build accepts every trace and each mutant is
rejected by a state mismatch on its named field. The clean build is replayed
again after the mutants.
"""
from pathlib import Path
import subprocess
import sys

work = Path(sys.argv[1])
CLEAN = ["successTest", "basenameTest", "usageTest", "readTest", "precedenceTest", "executionTest", "pairTest"]
MUTANTS = [("basename", "basenameTest", "why"), ("precedence", "precedenceTest", "why"),
           ("pin", "executionTest", "why"), ("switch", "executionTest", "stage"),
           ("output", "successTest", "out")]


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
for mutant, name, field in MUTANTS:
    code, output = replay(f"replay-{mutant}", name)
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"mutant {mutant} must fail on {field} (exit {code})\n{output}")
clean()
print(f"replayed {len(CLEAN)} traces and rejected {len(MUTANTS)} mutants")
