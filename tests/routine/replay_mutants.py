"""Replay controls for verify:routines.

Usage: python replay_mutants.py WORK_DIR

WORK_DIR holds `routine-replay` (clean), one `routine-replay-MUTANT` build per
planted defect and the ITF traces written by `quint test` and `quint run`. The
clean replay must accept every trace. Each mutant must be rejected by its named
witness with a state mismatch on the named field. A trace whose expected value
is changed must be rejected by the clean replay.
"""
import json
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

work = Path(sys.argv[1])

WITNESSES = [
    "disableReactivate", "overlapSetClear", "terminal", "stale", "retry", "rollback", "refusal",
    "earlyDue", "skip", "replace", "queue", "promotion", "concurrent", "crossOwner", "admission",
    "boundSuccess", "boundDesire", "boundProject", "boundOwner", "boundRevision", "boundRevocation",
    "boundCancellation", "boundStaleHead", "boundRollback", "boundReplay", "boundCrash", "boundFailure",
]
# Admission defects built here, from the repository root, beside the task's builds.
ACCESS_MUTANTS = [
    ("owner", "crossOwner", "outcome"), ("scope", "admission", "outcome"),
    ("bound-desire", "boundDesire", "bound.diagnostic"),
    ("bound-project", "boundProject", "bound.diagnostic"),
    ("bound-revoked", "boundRevocation", "bound.attempts"),
    ("bound-replay", "boundReplay", "bound.phase"),
]
# mutant, witness, field the mismatch must name
MUTANTS = [
    ("reactivate", "terminal", "outcome"),
    ("stale", "stale", "outcome"),
    ("double", "disableReactivate", "revision"),
    ("rollback", "rollback", "outcome"),
    ("early", "earlyDue", "outcome"),
    ("inclusive", "queue", "outcome"),
]

faults = fault_controls.wanted("verify:routines", fault_controls.defines(
    "ROUTINE_MUTANT", (row[0] for row in [*MUTANTS, *ACCESS_MUTANTS]), "odin/routine"))



def require(condition, message):
    if not condition:
        sys.exit(message)


def replay(binary, trace):
    result = subprocess.run([str(work / binary), str(trace)], text=True, capture_output=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


for name in WITNESSES:
    trace = work / f"{name}Test.itf.json"
    require(trace.is_file() and trace.stat().st_size > 0, f"Missing trace {trace.name}")

traces = sorted(work.glob("*.itf.json"))
seeded = [trace for trace in traces if trace.name.startswith("seeded")]
require(len(seeded) > 0, "Missing seeded traces")
for trace in traces:
    code, output = replay("routine-replay", trace)
    require(code == 0, f"The clean replay must accept {trace.name} (exit {code})\n{output}")

for mutant, name, field in ACCESS_MUTANTS if faults else ():
    built = subprocess.run(
        ["odin", "build", "odin/routine/replay", *check_modes.plain(), "-vet", "-vet-packages:main,routine",
         f"-define:ROUTINE_MUTANT={mutant}", f"-out:{(work / f'routine-replay-{mutant}').resolve()}"],
        cwd=Path(__file__).resolve().parents[2], text=True, capture_output=True, timeout=600)
    require(built.returncode == 0, f"The {mutant} mutant did not build\n{built.stdout}{built.stderr}")

for mutant, name, field in MUTANTS + ACCESS_MUTANTS if faults else ():
    code, output = replay(f"routine-replay-{mutant}", work / f"{name}Test.itf.json")
    require(code == 1 and "STATE_MISMATCH" in output and field in output,
            f"The {mutant} mutant must be rejected on {field} (exit {code})\n{output}")
    print(f"Mutant {mutant} rejected")


def integer(value):
    return int(value["#bigint"]) if isinstance(value, dict) else int(value)


path = work / "retryTest.itf.json"
trace = json.loads(path.read_text())
final = trace["states"][-1]["s"]
require(final["outcome"] == "replay", "The retry witness must end with a replay")
final["revision"] = {"#bigint": str(integer(final["revision"]) + 1)}
mutated = work / "mutated-retry.json"
mutated.write_text(json.dumps(trace))
code, output = replay("routine-replay", mutated)
require(code == 1 and "STATE_MISMATCH" in output and "revision" in output,
        f"The clean replay must reject a changed expected value (exit {code})\n{output}")
print("Changed expected value rejected")


trace = json.loads((work / "boundSuccessTest.itf.json").read_text())
final = trace["states"][-1]["bound"]
require(integer(final["attempts"]) == 1, "The bound success witness must attempt once")
final["attempts"] = {"#bigint": "0"}
mutated = work / "mutated-bound-attempts.json"
mutated.write_text(json.dumps(trace))
code, output = replay("routine-replay", mutated)
require(code == 1 and "STATE_MISMATCH" in output and "bound.attempts" in output,
        f"The clean replay must reject a changed attempt count (exit {code})\n{output}")
print("Changed bound attempt count rejected")
