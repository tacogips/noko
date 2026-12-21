"""Replay controls for verify:graphql-events.

Usage: python replay_mutants.py WORK_DIR

WORK_DIR holds `events-replay` (clean), one `events-replay-MUTANT` build per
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

work = Path(sys.argv[1])

# mutant, trace, field the mismatch must name
MUTANTS = [
    ("principal", "deniedPrincipalTest", "admitted"),
    ("zerolimit", "zeroLimitDeniedTest", "admitted"),
    ("secondgrant", "successTest", "readEnabled"),
    ("confirm", "failedConfirmationTest", "published"),
]


def replay(binary, trace):
    result = subprocess.run([str(work / binary), str(trace)], text=True, capture_output=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


for name in sorted({m[1] for m in MUTANTS} | {"failedProjectionTest", "interruptedGrantTest"}):
    trace = work / f"{name}.itf.json"
    if not trace.is_file() or trace.stat().st_size == 0:
        sys.exit(f"Missing trace {trace.name}")
    code, output = replay("events-replay", trace)
    if code != 0:
        sys.exit(f"The clean replay must accept {trace.name} (exit {code})\n{output}")

for mutant, name, field in MUTANTS:
    code, output = replay(f"events-replay-{mutant}", work / f"{name}.itf.json")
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
code, output = replay("events-replay", mutated)
if code != 1 or "STATE_MISMATCH" not in output or "published" not in output:
    sys.exit(f"The clean replay must reject a changed expected value (exit {code})\n{output}")
print("Changed expected value rejected")
