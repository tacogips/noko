"""Replay controls for verify:session-directory.

Usage: python replay_mutants.py WORK_DIR

WORK_DIR holds `directory-replay` (clean), one `directory-replay-MUTANT` build
per targeted fault and the ITF traces written by `quint test`. The clean replay
must accept every witness. Each mutant must be rejected by its named trace with
a state mismatch on the named field. A changed expected value must be rejected
by the clean replay. A missing binary or trace is a failure, never a rejection.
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
    ("confirmation", "staleTailTest", "matched"),
    ("limitfirst", "limitAfterFilterTest", "result"),
    ("tie", "tiedStartTest", "matched"),
    ("inclusive", "continuationTest", "result"),
    ("latestworkflow", "latestWorkflowTest", "result"),
]

faults = fault_controls.wanted("verify:session-directory", fault_controls.defines(
    "DIRECTORY_MUTANT", (row[0] for row in MUTANTS), "odin/sessiondirectory"))

CLEAN = [
    "denialTest",
    "staleTailTest",
    "tiedStartTest",
    "continuationTest",
    "emptySelectionTest",
    "limitAfterFilterTest",
    "latestWorkflowTest",
    "crossBootLatestTest",
    "missingCursorTest",
]


def replay(binary, trace):
    exe = work / binary
    if not exe.is_file():
        sys.exit(f"Missing replay binary {binary}")
    result = subprocess.run([str(exe), str(trace)], text=True, capture_output=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


for name in CLEAN:
    trace = work / f"{name}.itf.json"
    if not trace.is_file() or trace.stat().st_size == 0:
        sys.exit(f"Missing trace {trace.name}")
    code, output = replay("directory-replay", trace)
    if code != 0:
        sys.exit(f"The clean replay must accept {trace.name} (exit {code})\n{output}")

for mutant, name, field in MUTANTS if faults else ():
    code, output = replay(f"directory-replay-{mutant}", work / f"{name}.itf.json")
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"The {mutant} mutant must be rejected on {field} (exit {code})\n{output}")
    print(f"Mutant {mutant} rejected")

path = work / "tiedStartTest.itf.json"
trace = json.loads(path.read_text())
final = trace["states"][-1]
if final["published"] is not True:
    sys.exit("The tied start trace must end published")
final["published"] = False
mutated = work / "mutated-tie.itf.json"
mutated.write_text(json.dumps(trace))
code, output = replay("directory-replay", mutated)
if code != 1 or "STATE_MISMATCH" not in output or "published" not in output:
    sys.exit(f"The clean replay must reject a changed expected value (exit {code})\n{output}")
print("Changed expected value rejected")
