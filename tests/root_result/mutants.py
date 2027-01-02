"""Targeted production mutants for the root result decision.

Usage: python mutants.py ABSOLUTE_SCRATCH_DIR ITF_LIST_FILE

Each mutant is one literal edit of odin/rootresult in a private copy of the
tree. The unmutated copy must pass the replay first. Every mutant must build,
fail the replay and name the witness trace that diverged. A missing edit
target, a survivor or a build error stops the run. Standard library only.
The real tree is never written.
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
    sys.exit("usage: mutants.py ABSOLUTE_SCRATCH_DIR ITF_LIST_FILE")
SCRATCH, ITF_LIST = (Path(a) for a in sys.argv[1:])
ROOT = Path(__file__).resolve().parents[2]
SRC = "odin/rootresult/rootresult.odin"
FIXTURE = "examples/workflows/fanout.json"

# (name, old text, new text, witness that must diverge). The old text occurs once.
MUTANTS = [
    ("drop_digest", "\tif digest(candidate) != ev.declared.hash {return {denial = .Digest_Mismatch}}\n", "", "digest_mismatch_run"),
    ("drop_root_success", "\tif !ev.succeeded {return {denial = .Not_Succeeded}}\n", "", "failed_run"),
    ("drop_confirmation", "\tif !ev.confirmed {return {denial = .Unconfirmed}}\n", "", "stale_head_run"),
    ("drop_presence", "\tif !ev.present {return {denial = .Absent}}\n", "", "child_substitution_run"),
    ("drop_final_check", "\tif !ev.final_ok {return {denial = .Final_Binding}}\n", "", "late_denial_run"),
    ("drop_length", "\tif u64(len(candidate)) != u64(ev.declared.size) {return {denial = .Length_Mismatch}}\n", "", "length_mismatch_run"),
    ("drop_bound", "\tif len(candidate) > MAX_BYTES {return {denial = .Too_Large}}\n", "", "oversized_run"),
    ("write_on_empty", "\tif d.length == 0 {return .Empty, .None}\n", "", "empty_run"),
    ("write_on_denial", "\tif !d.authorized {return .Denied, d.denial}\n", "\tif !d.authorized {_ = write(ctx, candidate); return .Denied, d.denial}\n", "stale_head_run"),
]


def copy_tree(dst):
    if dst.exists():
        shutil.rmtree(dst)
    dst.mkdir(parents=True)
    (dst / "odin").mkdir()
    for entry in (ROOT / "odin").iterdir():
        if entry.name == "rootresult":
            shutil.copytree(entry, dst / "odin" / entry.name)
        else:
            os.symlink(entry, dst / "odin" / entry.name)
    os.symlink(ROOT / "vendor", dst / "vendor")
    os.symlink(ROOT / "examples", dst / "examples")
    if not (dst / FIXTURE).is_file():
        sys.exit(f"missing fixture {FIXTURE} in private tree")
    (dst / "tests").mkdir()
    shutil.copytree(ROOT / "tests/root_result", dst / "tests/root_result")


def run_replay(tree, tag):
    env = {**os.environ, "RR_ITF_LIST": str(ITF_LIST)}
    cmd = ["odin", "test", str(tree / "tests/root_result/native"), *check_modes.plain(), "-vet",
           "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
           "-define:ODIN_TEST_NAMES=root_result_native.itf_traces_replay_production",
           f"-out:{SCRATCH}/mutant-{tag}"]
    return subprocess.run(cmd, env=env, capture_output=True, text=True, cwd=tree)


if not fault_controls.wanted("verify:root-result", [
        (name, SRC, old) for name, old, _, _ in MUTANTS]):
    sys.exit(0)

SCRATCH.mkdir(parents=True, exist_ok=True)
base = SCRATCH / "base"
copy_tree(base)
r = run_replay(base, "base")
if r.returncode != 0:
    sys.exit("unmutated copy failed the replay:\n" + r.stdout[-2000:] + r.stderr[-2000:])

bad = []
for name, old, new, witness in MUTANTS:
    tree = SCRATCH / name
    copy_tree(tree)
    path = tree / SRC
    text = path.read_text()
    if text.count(old) != 1:
        sys.exit(f"mutant {name}: edit target not found exactly once in {SRC}")
    path.write_text(text.replace(old, new))
    res = run_replay(tree, name)
    out = res.stdout + res.stderr
    if "Error:" in out or "Failed to" in out:
        bad.append(f"{name}: build or fixture error, not a rejection\n{out[-800:]}")
    elif res.returncode == 0:
        bad.append(f"{name}: survived")
    elif witness not in out:
        bad.append(f"{name}: did not diverge on witness {witness}\n{out[-800:]}")
    else:
        print(f"mutant {name}: killed on {witness}")
if bad:
    sys.exit("\n".join(bad))
print(f"{len(MUTANTS)} mutants killed")
