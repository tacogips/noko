"""Replay controls for verify:graphql-models.

Usage: python replay_mutants.py WORK_DIR

WORK_DIR holds `models-replay` (clean), one `models-replay-MUTANT` build per
targeted fault and the ITF traces written by `quint test`. The clean replay
must accept every trace, including those of the other witnesses. Each mutant
must be rejected by its named trace with a state mismatch on the named field.
A trace whose expected value is changed must be rejected by the clean replay,
so an expected value is never used as the actual answer. A build failure never
counts as a rejection because every binary must exist and run.
"""
import json
import subprocess
import sys
from pathlib import Path

work = Path(sys.argv[1])

# mutant, trace, field the mismatch must name
MUTANTS = [
    ("identity", "foreignIdentityTest", "identified"),
    ("secondgrant", "successTest", "readEnabled"),
    ("publishfail", "failedReadTest", "published"),
    ("revive", "interruptedGrantTest", "granted"),
]
CLEAN = [
    "successTest",
    "skippedRootTest",
    "foreignIdentityTest",
    "failedReadTest",
    "projectionFailureTest",
    "interruptedGrantTest",
    "deniedFieldTest",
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
    code, output = replay("models-replay", trace)
    if code != 0:
        sys.exit(f"The clean replay must accept {trace.name} (exit {code})\n{output}")

for mutant, name, field in MUTANTS:
    code, output = replay(f"models-replay-{mutant}", work / f"{name}.itf.json")
    if code != 1 or "STATE_MISMATCH" not in output or field not in output:
        sys.exit(f"The {mutant} mutant must be rejected on {field} (exit {code})\n{output}")
    print(f"Mutant {mutant} rejected")

# An edited expected value must be rejected by the clean replay.
path = work / "successTest.itf.json"
trace = json.loads(path.read_text())
final = trace["states"][-1]
if final["published"] is not True:
    sys.exit("The success trace must end published")
final["published"] = False
mutated = work / "mutated-success.itf.json"
mutated.write_text(json.dumps(trace))
code, output = replay("models-replay", mutated)
if code != 1 or "STATE_MISMATCH" not in output or "published" not in output:
    sys.exit(f"The clean replay must reject a changed expected value (exit {code})\n{output}")
print("Changed expected value rejected")

# The clean replay accepts every trace again after the mutants.
for name in CLEAN:
    code, output = replay("models-replay", work / f"{name}.itf.json")
    if code != 0:
        sys.exit(f"The clean replay must accept {name} again (exit {code})\n{output}")
print("Clean replay accepted again")
