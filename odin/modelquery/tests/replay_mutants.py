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
import copy
import json
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import fault_controls  # noqa: E402

work = Path(sys.argv[1])

# mutant, trace, field the mismatch must name
MUTANTS = [
    ("identity", "foreignIdentityTest", "identified"),
    ("secondgrant", "successTest", "readEnabled"),
    ("publishfail", "failedReadTest", "published"),
    ("revive", "interruptedGrantTest", "granted"),
]

faults = fault_controls.wanted("verify:graphql-models", fault_controls.defines(
    "MODELS_MUTANT", (row[0] for row in MUTANTS), "odin/modelquery"))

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

for mutant, name, field in MUTANTS if faults else ():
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
if faults:
    for name in CLEAN:
        code, output = replay("models-replay", work / f"{name}.itf.json")
        if code != 0:
            sys.exit(f"The clean replay must accept {name} again (exit {code})\n{output}")
    print("Clean replay accepted again")


# The old directed traces remain in the gate. Generate a disjoint set here so
# the exact terminal action and the reachable failure also reach native replay.
prefix = ["init", "identify"]
read = prefix + ["check", "dispatch", "settle"]
paths = {
    "reachableFailedReadTest": read,
    "skippedTerminalRepeatTest": prefix + ["finish"] * 3,
    "publishedTerminalRepeatTest": read + ["finish"] * 3,
    "failedTerminalRepeatTest": read + ["finish"] * 3,
}
files = {name: work / f"{name}.itf.json" for name in paths}
for path in files.values():
    path.unlink(missing_ok=True)
module = "graphql_models"
subprocess.run(
    ["quint", "test", f"odin/modelquery/{module}.qnt", f"--main={module}",
     "--match=^(" + "|".join(paths) + ")$", "--backend", "rust", "--seed=12345",
     "--out-itf", str(work / "{test}.itf.json")],
    check=True, timeout=60,
)
clean = "models-replay"
changed = work / "mutated-terminal.itf.json"


def flip(value):
    if type(value) is bool:
        return not value
    return {"#bigint": "1" if value == {"#bigint": "0"} else "0"}


def rejection(binary, path, step, op, kind, field=None):
    code, output = replay(binary, path)
    lines = output.splitlines()
    expected = f"{path} step {step} action {op} kind {kind}"
    if code != 1 or not lines or lines[0] != expected or (field is not None and field not in lines):
        sys.exit(f"Expected {expected}, {field} (exit {code})\n{output}")


def write_control(trace):
    changed.write_text(json.dumps(trace))
    return changed


for name, actions in paths.items():
    path = files[name]
    if not path.is_file() or not path.stat().st_size:
        sys.exit(f"Missing new trace {path}")
    trace = json.loads(path.read_text())
    states = trace["states"]
    if [row["inp"]["op"] for row in states] != actions:
        sys.exit(f"Unexpected action path in {path}")
    code, output = replay(clean, path)
    if code != 0:
        sys.exit(f"New clean trace {path} was refused (exit {code})\n{output}")
    if name == "reachableFailedReadTest":
        row = states[-1]
        if (row["inp"]["readOk"] is not False or row["inp"]["projected"] is not False
                or row["granted"] or row["published"] or not row["failed"]
                or row["reads"] != {"#bigint": "1"}):
            sys.exit(f"Unexpected failed-read settlement in {path}")
        if faults:
            rejection("models-replay-publishfail", path, len(states) - 1, "settle", "STATE_MISMATCH",
                      "  field published: expected false actual true")
        continue

    first = len(states) - 3
    values = lambda row: {k: v for k, v in row.items() if k != "#meta"}
    if any(values(row) != values(states[first]) for row in states[first + 1:]):
        sys.exit(f"Terminal state changed in {path}")
    for index in range(first + 1, len(states)):
        for field in trace["vars"]:
            if field == "inp":
                continue
            wrong = copy.deepcopy(trace)
            before = states[index][field]
            after = flip(before)
            wrong["states"][index][field] = after
            render = lambda value: str(value).lower() if type(value) is bool else value["#bigint"]
            rejection(clean, write_control(wrong), index, "finish", "STATE_MISMATCH",
                      f"  field {field}: expected {render(after)} actual {render(before)}")
    for field, value in states[first]["inp"].items():
        if field == "op":
            continue
        for indexes in ([first + 1], range(first, len(states))):
            wrong = copy.deepcopy(trace)
            for index in indexes:
                wrong["states"][index]["inp"][field] = flip(value)
            rejection(clean, write_control(wrong), indexes[0], "finish", "ACTION_REJECTED")
    for op in ("dispatch", "check"):
        wrong = copy.deepcopy(trace)
        valid = json.loads((work / "successTest.itf.json").read_text())
        inp = next(row["inp"] for row in valid["states"] if row["inp"]["op"] == op)
        wrong["states"].append({**states[-1], "#meta": {"index": len(states)}, "inp": inp})
        rejection(clean, write_control(wrong), len(states), op, "ACTION_REJECTED")
    code, output = replay(clean, path)
    if code != 0:
        sys.exit(f"Restored clean trace {path} was refused (exit {code})\n{output}")
    print(f"{name} accepted unchanged repeats and refused changed fields and illegal actions")
if faults:
    print("Reachable failed-read publication mutant rejected at settle")
