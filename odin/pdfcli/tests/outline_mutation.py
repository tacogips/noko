"""Negative controls for the outline replay (verify:pdf-outline).

Usage: python outline_mutation.py WORK_DIR

WORK_DIR holds `outline-replay` (clean), `outline-replay-seeded` (built with the
page-minus-one defect between the library and the renderer) and the traces
written by `quint test`. The clean replay must accept every trace. The seeded
replay must reject the fixed first-page trace, naming a row field. The clean
replay must also reject a trace whose expected final page was changed from 1
to 0, so an expected value can never be used as the actual answer.
"""
import json
import subprocess
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import fault_controls  # noqa: E402

work = Path(sys.argv[1])
faults = fault_controls.wanted("verify:pdf-outline", [
    ("page-minus-one", "odin/pdfcli/outline_replay/main.odin", "#config(OUTLINE_SEED_DEFECT,"),
])
trace_path = work / "first_page_run.itf.json"
trace = json.loads(trace_path.read_text())


def replay(binary, *files):
    result = subprocess.run([str(work / binary), *map(str, files)], text=True, capture_output=True, timeout=60)
    return result.returncode, result.stdout + result.stderr


code, output = replay("outline-replay", trace_path)
if code != 0:
    sys.exit(f"The clean replay must accept first_page_run (exit {code})\n{output}")

if faults:
    code, output = replay("outline-replay-seeded", trace_path)
    if code != 1 or "STATE_MISMATCH" not in output:
        sys.exit(f"The seeded page-minus-one defect must be rejected (exit {code})\n{output}")
    print("Seeded page-minus-one defect rejected")

final = trace["states"][-1]
first = final["rows"][0]
if first["page"] != {"#bigint": "1"} or first["hasPage"] is not True:
    sys.exit("The first-page trace must end with a resolved first page")
first["page"] = {"#bigint": "0"}
mutated = work / "mutated-first-page.itf.json"
mutated.write_text(json.dumps(trace))
code, output = replay("outline-replay", mutated)
if code != 1 or "STATE_MISMATCH" not in output or "rowPage" not in output:
    sys.exit(f"The clean replay must reject a changed expected page (exit {code})\n{output}")
print("Changed expected page rejected")
