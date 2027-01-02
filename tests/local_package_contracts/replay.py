"""Replay controls: python -B replay.py WORK_DIR

WORK_DIR holds `replay`, one `replay-MUTANT` per fault and the ITF traces of
the named Quint tests. The clean build accepts every trace and each mutant is
rejected by a state mismatch on its named field.
"""
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

work = Path(sys.argv[1])
CLEAN = ["successTest", "initTest", "rootTest", "digestTest", "receiptTest", "identityTest", "staleTest",
         "cancelTest", "dependencyTest", "gateTest", "filterTest", "refreshTest"]
MUTANTS = [("alltags", "filterTest", "rows"), ("refresh", "refreshTest", "status"),
           ("receipt", "receiptTest", "status"), ("root", "rootTest", "status"),
           ("digest", "digestTest", "status"), ("dependency", "dependencyTest", "status"),
           ("gate", "gateTest", "status"), ("earlylimit", "filterTest", "rows"),
           ("overwrite", "initTest", "writes"), ("lost", "staleTest", "accepted")]

faults = fault_controls.wanted("verify:local-package-contracts", [
    *fault_controls.defines("PKG_MUTANT", (row[0] for row in MUTANTS), "odin/pkgview"),
    *fault_controls.defines("PUB_MUTANT", ("stale",), "tests/package_archive/replay"),
])



def replay(binary, name):
    trace = work / f"{name}.itf.json"
    if not trace.is_file() or trace.stat().st_size == 0:
        sys.exit(f"missing trace {trace.name}")
    done = subprocess.run([str(work / binary), str(trace)], text=True, capture_output=True, timeout=60)
    return done.returncode, done.stdout + done.stderr


for name in CLEAN:
    code, output = replay("replay", name)
    if code != 0:
        sys.exit(f"clean replay rejected {name} (exit {code})\n{output}")
for mutant, name, field in MUTANTS if faults else ():
    code, output = replay(f"replay-{mutant}", name)
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"mutant {mutant} must fail on {field} (exit {code})\n{output}")
print(f"replayed {len(CLEAN)} traces and rejected {len(MUTANTS) if faults else 0} mutants")
