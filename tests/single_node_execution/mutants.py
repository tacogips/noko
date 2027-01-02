"""Targeted production mutants for the standalone node decisions.

Usage: python mutants.py ABSOLUTE_SCRATCH_DIR ITF_DIR

Each mutant is one literal edit of odin/noderun/decide.odin in a private copy.
The unmutated copy must replay every witness first. Every mutant must build,
fail the replay and report the expected diverging field. The real tree is never
written. Standard library only.
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: mutants.py ABSOLUTE_SCRATCH_DIR ITF_DIR")
SCRATCH, ITF_DIR = (Path(a) for a in sys.argv[1:])
ROOT = Path(__file__).resolve().parents[2]
SRC = "odin/noderun/decide.odin"

# name, old text, new text, witness, diverging field
MUTANTS = [
    ("accept_changed", "f.bytes_unchanged && ", "", "changed_run", "phase"),
    ("infer_grant", " && f.no_grant", "", "grant_run", "phase"),
    ("create_twice", "g == nil || g.spent", "g == nil", "success_run", "creates"),
    ("ignore_cancel", " && !f.cancelled", "", "cancel_before_run", "phase"),
    ("accept_stale", " && e.same_revision", "", "stale_receipt_run", "outcome"),
    ("seed_bytes", "if e.output_verified {\n\t\t\treturn .Completed, true\n\t\t}", "return .Completed, true", "unverified_run", "outcome"),
    ("failure_as_success", "case .Failed:\n\t\treturn .Failed, false", "case .Failed:\n\t\treturn .Completed, true", "failed_run", "outcome"),
]


def copy_tree(dst):
    """Copy only the replayed package and its local imports. No links."""
    if dst.exists():
        shutil.rmtree(dst)
    for name in ("noderun", "flowplan", "agentaccess", "datastep", "statestep", "cachepolicy",
                 "stdoutprojection", "launchvalues"):
        shutil.copytree(ROOT / "odin" / name, dst / "odin" / name)


def replay(tree, tag, traces):
    binary = SCRATCH / f"replay-{tag}"
    built = subprocess.run(["odin", "build", str(tree / "odin/noderun/replay"), *check_modes.plain(), "-vet", f"-out:{binary}"],
                           capture_output=True, text=True, cwd=tree)
    if built.returncode != 0:
        sys.exit(f"{tag}: build failed\n{built.stdout}{built.stderr}")
    return subprocess.run([str(binary), *map(str, traces)], capture_output=True, text=True, timeout=120)


if not fault_controls.wanted("verify:single-node-execution", [
    (name, SRC, old) for name, old, _, _, _ in MUTANTS
    ]):
    sys.exit(0)
SCRATCH.mkdir(parents=True, exist_ok=True)
traces = sorted(ITF_DIR.glob("*.itf.json"))
if len(traces) != 10:
    sys.exit(f"expected 10 witness traces, found {len(traces)}")
base = SCRATCH / "base"
copy_tree(base)
control = replay(base, "base", traces)
if control.returncode != 0:
    sys.exit("unmutated copy failed the replay\n" + control.stdout + control.stderr)

bad = []
for name, old, new, witness, field in MUTANTS:
    tree = SCRATCH / name
    copy_tree(tree)
    path = tree / SRC
    text = path.read_text()
    if text.count(old) != 1:
        sys.exit(f"mutant {name}: edit target not found exactly once")
    path.write_text(text.replace(old, new))
    result = replay(tree, name, [ITF_DIR / f"{witness}.itf.json"])
    line = result.stderr.strip()
    if result.returncode != 1 or f"{witness}.itf.json" not in line or not line.endswith(f": {field}"):
        bad.append(f"{name}: exit {result.returncode} {line}")
    else:
        print(f"rejected {name}: {line.rsplit('/', 1)[-1]}")
if bad:
    sys.exit("surviving or misreported mutants\n" + "\n".join(bad))
