"""An expected output must never be used as the actual answer by the ITF replay."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from trace_refusals import REFUSALS, ROOT, capture

package, directory = sys.argv[1:]
work = Path(directory)
refusals = [case for case in REFUSALS if f"odin/{case.package}" == package]
refusal_results = []
if refusals:
    evidence_root = ROOT / ".raven"
    evidence_root.mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix=f"{Path(package).name}-refusals.", dir=evidence_root))
    print(f"Trace refusal evidence: {evidence}", flush=True)
    refusal_results = [capture(case, (work / "replay").absolute(), evidence) for case in refusals]
case, field = {
    "odin/flowgraph": ("success_run", "k"),
    "odin/pdfcli": ("success_run", "publications"),
    "odin/aicli": ("success_run", "launches"),
    "odin/adapter": ("success_run", "opens"),
    "odin/cliargs": ("terminator_run", "hasTerminator"),
}[package]
trace = json.loads((work / f"{case}.itf.json").read_text())
# Keep the operation and inputs intact. Substitute another well-typed value
# for a single observed output in a row from an already successful run.
state = trace["states"][-1]
if package == "odin/flowgraph":
    if int(state[field]["#bigint"]) <= 0:
        sys.exit("The successful trace must include a pivot")
    state[field] = {"#bigint": "0"}
elif field in ("opens", "launches", "publications"):
    if state[field] != {"#bigint": "1"}:
        sys.exit("The positive fixture must perform the effect exactly once")
    state[field] = {"#bigint": "0"}
else:
    if state[field] is not True:
        sys.exit("The terminator fixture must retain the argument boundary")
    state[field] = False
path = work / f"mutated-{field}.itf.json"
path.write_text(json.dumps(trace))


def reject(file, *expected):
    result = subprocess.run([work / "replay", file], text=True, capture_output=True, timeout=20)
    output = result.stdout + result.stderr
    if any(marker in output for marker in (
        "SYNTHETIC-CLI-MARKER", "SYNTHETIC-PDF-MARKER", "SYNTHETIC-FLOWGRAPH-MARKER",
    )):
        sys.exit(f"Replay exposed an argument in diagnostics from {file.name}")
    if result.returncode != 1 or any(text not in output for text in expected):
        sys.exit(f"Expected rejection of {file.name} with {expected} (exit {result.returncode})")
    print(f"Replay rejected {file.name}")


reject(path, "STATE_MISMATCH", f"field {field}: expected")
if package == "odin/flowgraph":
    original = json.loads((work / f"{case}.itf.json").read_text())
    row = original["states"][-1]
    if not row["cells"]:
        sys.exit("The successful trace must include an observed matrix")
    row["cells"][0] = not row["cells"][0]
    cells = work / "mutated-cells.itf.json"
    cells.write_text(json.dumps(original))
    reject(cells, "STATE_MISMATCH", "field cells")
    row["cells"][0] = not row["cells"][0]
    if row["edges"] == row["edges"][::-1]:
        sys.exit("The successful trace must exercise ordered edges")
    row["edges"].reverse()
    reordered = work / "reordered-edges.itf.json"
    reordered.write_text(json.dumps(original))
    reject(reordered, "STATE_MISMATCH", "field edges")
if package == "odin/aicli":
    # Bad expected values must not be echoed in a mismatch report. Exercise
    # the other enum fields and unsigned operands in an otherwise valid row.
    trace["states"] = trace["states"][:1]
    row = trace["states"][0]
    for name in ("stop", "stdout", "consent", "source", "reason", "code",
                 "bytes", "budget", "elapsed", "promptLen", "deadlineMs", "exitCode",
                 "launches", "stdinReads", "faults", "limitMs"):
        is_operand = name in ("bytes", "budget", "elapsed")
        record = row["inp"] if is_operand else row
        saved = record[name]
        # exitCode is -1 until Done. Other counts must be nonnegative.
        if isinstance(saved, dict) and "#bigint" in saved:
            record[name] = {"#bigint": "-2" if name == "exitCode" else "-1"}
        else:
            record[name] = "SYNTHETIC-CLI-MARKER"
        path = work / f"invalid-{name}.itf.json"
        path.write_text(json.dumps(trace))
        reject(path, "DECODE")
        record[name] = saved

if not all(refusal_results):
    sys.exit("Required trace refusal failed")
