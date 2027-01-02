"""Targeted production mutants for workflow usage accounting.

Usage: python mutants.py ABSOLUTE_SCRATCH_DIR ITF_LIST_FILE FIXTURE_DIR

Each mutant is one literal source edit of odin/flowrun, odin/flowusage or
odin/agentusage in a private copy of the tree. The unmutated copy must pass the native suite first.
Every mutant must then build and fail it. A missing edit target, a mutant
that passes or a build failure that is not a test failure stops the run.
Standard library only. The real tree is never written.
"""
import os
import shutil
import subprocess
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if len(sys.argv) != 4 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: mutants.py ABSOLUTE_SCRATCH_DIR ITF_LIST_FILE FIXTURE_DIR")
SCRATCH, ITF_LIST, FIXTURE = (Path(a) for a in sys.argv[1:])
ROOT = Path(__file__).resolve().parents[2]

# (name, file, old, new). The old text must occur exactly once.
MUTANTS = [
    ("count_on_ready", "odin/flowrun/usage.odin", "\tslot^ = snap\n\tc.count += 1\n", "\tslot^ = snap\n\tc.count += 2\n"),
    ("merge_by_step", "odin/flowusage/flowusage.odin", "= s.ticket.serial,", "= s.ticket.step,"),
    ("missing_as_zero", "odin/agentusage/project.odin", "if classify_field(s, f) == .Complete {",
     "if classify_field(s, f) != .Invalid {"),
    ("publish_after_cancel", "odin/flowrun/usage.odin", "\tif job.owner != nil && job_stop_requested(job) {\n\t\treturn {}, false\n\t}\n", ""),
    ("duplicate_double_count", "odin/flowrun/usage.odin", "\t\tif slot^ != snap {\n\t\t\tc.failed = true\n\t\t}\n\t\treturn\n",
     "\t\tc.count += 1\n\t\treturn\n"),
]


def copy_tree(dst):
    if dst.exists():
        shutil.rmtree(dst)
    dst.mkdir(parents=True)
    (dst / "odin").mkdir()
    for entry in (ROOT / "odin").iterdir():
        if entry.name in ("agentusage", "flowrun", "flowusage"):
            shutil.copytree(entry, dst / "odin" / entry.name, ignore=shutil.ignore_patterns(".raven"))
        else:
            os.symlink(entry, dst / "odin" / entry.name)
    os.symlink(ROOT / "vendor", dst / "vendor")
    os.symlink(ROOT / "examples", dst / "examples")
    (dst / "tests").mkdir()
    shutil.copytree(ROOT / "tests/workflow_usage", dst / "tests/workflow_usage")


def run_native(tree, tag):
    env = {**os.environ, "WFU_ITF_LIST": str(ITF_LIST), "WFU_FIXTURE": str(FIXTURE)}
    cmd = ["odin", "test", str(tree / "tests/workflow_usage/native"), *check_modes.plain(), "-vet",
           "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
           f"-out:{SCRATCH}/mutant-{tag}"]
    return subprocess.run(cmd, env=env, capture_output=True, text=True, cwd=tree)


if not fault_controls.wanted("verify:workflow-usage", [
    (name, rel, old) for name, rel, old, _ in MUTANTS
    ]):
    sys.exit(0)
SCRATCH.mkdir(parents=True, exist_ok=True)
base = SCRATCH / "base"
copy_tree(base)
r = run_native(base, "base")
if r.returncode != 0:
    sys.exit("unmutated copy failed the native suite:\n" + r.stdout[-2000:] + r.stderr[-2000:])

bad = []
for name, rel, old, new in MUTANTS:
    tree = SCRATCH / name
    copy_tree(tree)
    path = tree / rel
    text = path.read_text()
    if text.count(old) != 1:
        sys.exit(f"mutant {name}: edit target not found exactly once in {rel}")
    path.write_text(text.replace(old, new))
    res = run_native(tree, name)
    out = res.stdout + res.stderr
    if res.returncode == 0:
        bad.append(f"{name}: survived")
    elif "tests failed" not in out.lower() and "test failed" not in out.lower():
        bad.append(f"{name}: failed without a test failure (build error?)\n{out[-800:]}")
    else:
        print(f"mutant {name}: killed")
if bad:
    sys.exit("\n".join(bad))
print(f"{len(MUTANTS)} mutants killed")
