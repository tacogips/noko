"""An expected output must never be used as the actual answer by the ITF replay."""
import json
from pathlib import Path
import subprocess
import sys

package, directory = sys.argv[1:]
work = Path(directory)
case, field = {
    "odin/pdfcli": ("success_run", "publications"),
    "odin/aicli": ("success_run", "launches"),
    "odin/adapter": ("success_run", "opens"),
    "odin/cliargs": ("terminator_run", "hasTerminator"),
}[package]
trace = json.loads((work / f"{case}.itf.json").read_text())
# Keep the operation and inputs intact. Substitute another well-typed value
# for a single observed output in a row from an already successful run.
state = trace["states"][-1]
if field in ("opens", "launches", "publications"):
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
    if "SYNTHETIC-CLI-MARKER" in output or "SYNTHETIC-PDF-MARKER" in output:
        sys.exit(f"Replay exposed an argument in diagnostics from {file.name}")
    if result.returncode != 1 or any(text not in output for text in expected):
        sys.exit(f"Expected rejection of {file.name} with {expected} (exit {result.returncode})")
    print(f"Replay rejected {file.name}")


reject(path, "STATE_MISMATCH", f"field {field}: expected")
if package == "odin/cliargs":
    invalid = Path(package) / "tests/invalid"
    reject(invalid / "argv.itf.json", "field argv_equal")
    reject(invalid / "marker.itf.json", "DECODE")
if package == "odin/pdfcli":
    reject(Path(package) / "tests/invalid/marker.itf.json", "DECODE")
if package == "odin/aicli":
    reject(Path(package) / "tests/invalid/marker.itf.json", "DECODE")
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
