"""Negative controls for the publication replay (verify:pdf-inspection).

Usage: python -B mutation.py WORK_DIR

WORK_DIR holds `replay` (clean build), `replay-mutant-1`, `replay-mutant-2` and
`replay-mutant-3` (the production decision built with one seeded defect each)
and the ITF traces written by `quint test`.

The clean replay must accept every named witness. Each mutant must be rejected
by its own witness at the intended step and accepted by every other witness, so
a mismatch can only come from the seeded defect. Missing witnesses, malformed
traces and a runner that cannot start are errors, never passes.
"""
import json
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import fault_controls  # noqa: E402

WITNESSES = [
    "success_run", "equality_run", "budget_over_run", "overflow_run", "denied_grant_run",
    "missing_file_run", "byte_mismatch_run", "collision_run", "late_report_failure_run",
]
# mutant -> (witness it must reject, action at the first divergence)
MUTANTS = {
    1: ("overflow_run", "Admit"),
    2: ("byte_mismatch_run", "Verify"),
    3: ("collision_run", "Rename"),
}

if len(sys.argv) != 2:
    sys.exit("usage: mutation.py WORK_DIR")
work = Path(sys.argv[1])
faults = fault_controls.wanted("verify:pdf-inspection", [
    (f"PDF_INSPECT_MUTANT={number}", "odin/pdfinspect/decision.odin", "#config(PDF_INSPECT_MUTANT,")
    for number in MUTANTS
])


def replay(binary, *files):
    path = work / binary
    if not path.is_file():
        sys.exit(f"missing runner {path.name}")
    try:
        result = subprocess.run([str(path), *map(str, files)], text=True, capture_output=True, timeout=120)
    except OSError as err:
        sys.exit(f"runner {path.name} cannot start: {err}")
    return result.returncode, result.stdout + result.stderr


traces = {}
for name in WITNESSES:
    path = work / f"{name}.itf.json"
    if not path.is_file() or path.stat().st_size == 0:
        sys.exit(f"missing witness trace {name}")
    try:
        data = json.loads(path.read_text())
    except ValueError as err:
        sys.exit(f"malformed witness trace {name}: {err}")
    if not isinstance(data.get("states"), list) or len(data["states"]) < 2:
        sys.exit(f"witness {name} has no steps")
    first = data["states"][0]
    if first["inp"]["op"] != "init":
        sys.exit(f"witness {name} does not record init")
    for state in data["states"]:
        if set(state["inp"]) != {"op", "used", "files", "bytes", "ok"}:
            sys.exit(f"witness {name} does not record every input")
    traces[name] = path

for name, path in traces.items():
    code, out = replay("replay", path)
    if code != 0:
        sys.exit(f"the clean replay must accept {name} (exit {code})\n{out}")
print("clean replay accepted", len(traces), "witnesses")

for number, (target, action) in MUTANTS.items() if faults else ():
    binary = f"replay-mutant-{number}"
    for name, path in traces.items():
        code, out = replay(binary, path)
        if name == target:
            if code != 1 or "STATE_MISMATCH" not in out:
                sys.exit(f"mutant {number} must be rejected on {name} (exit {code})\n{out}")
            if f"action {action} kind STATE_MISMATCH" not in out:
                sys.exit(f"mutant {number} must diverge at the {action} step of {name}\n{out}")
        elif code != 0:
            sys.exit(f"mutant {number} must still pass {name} (exit {code})\n{out}")
    print(f"mutant {number} rejected on {target} at {action}")

# A changed expectation, a malformed trace and a missing trace are all rejected.
trace = json.loads(traces["success_run"].read_text())
trace["states"][-1]["committed"] = False
changed = work / "changed-expectation.itf.json"
changed.write_text(json.dumps(trace))
code, out = replay("replay", changed)
if code != 1 or "STATE_MISMATCH" not in out or "committed" not in out:
    sys.exit(f"the clean replay must reject a changed expectation (exit {code})\n{out}")

broken = work / "malformed.itf.json"
broken.write_text(traces["success_run"].read_text()[:-40])
code, out = replay("replay", broken)
if code == 0:
    sys.exit("a malformed trace must be rejected")

wrong_op = json.loads(traces["success_run"].read_text())
wrong_op["states"][1]["inp"]["op"] = "Frobnicate"
bad_op = work / "unknown-op.itf.json"
bad_op.write_text(json.dumps(wrong_op))
code, out = replay("replay", bad_op)
if code == 0:
    sys.exit("an unknown operation must be rejected")

code, out = replay("replay", work / "no-such-trace.itf.json")
if code == 0:
    sys.exit("a missing trace must be rejected")
print("changed, malformed, unknown and missing traces rejected")
