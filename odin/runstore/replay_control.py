"""Check replay compares production observations with the trace, including restoration.

Usage: python -B odin/runstore/replay_control.py RUNNER FINISH_TRACE OUTPUT_DIR
Generated mutated traces stay in the supplied evidence directory.
"""
import copy
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import fixture_cwd

if len(sys.argv) != 4:
    raise SystemExit(__doc__)
runner, source, output = map(Path, sys.argv[1:])
output.mkdir(parents=True, exist_ok=True)
original = source.read_bytes()
trace = json.loads(original)
row = trace["states"][-1]
if row["inp"]["op"] != "inspect" or row["cur"]["head"] != {"#bigint": "4"}:
    raise SystemExit("unexpected finish trace")


def run(path, expected, marker=None):
    result = subprocess.run([str(runner.resolve()), str(path.resolve())], capture_output=True, text=True, timeout=30, cwd=fixture_cwd())
    text = result.stdout + result.stderr
    if result.returncode != expected or (marker is not None and marker not in text):
        raise SystemExit(f"{path}: expected exit {expected} and {marker!r}, got {result.returncode}:\n{text}")
    print(f"{path.name}: exit {result.returncode}")


run(source, 0)
for field, value in (("head", {"#bigint": "3"}), ("phase", "Ready"),
                     ("receipt", "Absent"), ("launches", {"#bigint": "0"})):
    changed = copy.deepcopy(trace)
    changed["states"][-1]["cur"][field] = value
    path = output / f"mutated-{field}.itf.json"
    path.write_text(json.dumps(changed))
    run(path, 1, "STATE_MISMATCH")
if source.read_bytes() != original:
    raise SystemExit("original trace changed")
run(source, 0)
