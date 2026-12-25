"""Source mutation controls of verify:matrix.

Copies the three packages into a scratch tree, shows that the clean tree passes,
then applies one replacement at a time. Each mutant must compile and fail the
named test.

Usage: mutations.py <new scratch directory>
"""
import atexit
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import job_record  # noqa: E402

LIMIT = 1800
WORKERS = 2
PACKAGES = ("specialist", "specialisthost", "specialistcli")
HOST = "specialisthost"
# label, package and file of the change, the text, its replacement, the test of
# odin/specialisthost that must fail.
MUTANTS = (
    ("position_not_compared", "specialist", "matrix.odin",
     "return has_now == had_then && (!has_now || equal)", "return true || equal || has_now || had_then",
     "page_and_position_commit_together"),
    ("old_store_replays", HOST, "lifecycle_darwin.odin",
     "cursors_present(store.db)", "extensions_present(store.db)", "older_store_keeps_its_position"),
    ("no_fence", "specialist", "matrix.odin",
     "return delivering && generation_matches", "return delivering || (generation_matches && false)",
     "old_generation_cannot_settle"),
    ("endless_resend", "specialist", "matrix.odin",
     "return !has_first || age_s < RESEND_WINDOW_S", "return true || has_first || age_s < RESEND_WINDOW_S",
     "unknown_sends_expire"),
    ("forget_unknown", "specialist", "matrix.odin",
     "if !was_unknown {return .Retry, false}", "if !was_unknown || was_unknown {return .Retry, false}",
     "unknown_sends_expire"),
    ("latch_lost", HOST, "matrix_darwin.odin",
     "DO UPDATE SET latched=1", "DO UPDATE SET latched=0", "unknown_sends_expire"),
    ("visible_to_all", HOST, "matrix_darwin.odin",
     "principal := deterministic_id({scope.account, event.actor, scope.room, event.thread})",
     "principal := deterministic_id({scope.account, scope.room, event.thread})", "control_is_scoped"),
)


def private(path):
    """The rule of open_store: no ancestor that others can write."""
    for directory in path.parents:
        info = os.stat(directory)
        if info.st_uid not in (0, os.geteuid()) or stat.S_IMODE(info.st_mode) & 0o022:
            return False
    return True


def scratch_tmp(record, tree):
    """TMPDIR for the store tests: below the tree, else below the per-user
    temporary directory."""
    base = tree
    if not private(base / "x"):
        argv = ["getconf", "DARWIN_USER_TEMP_DIR"]
        with record.command(argv) as entry:
            done = subprocess.run(argv, check=True, stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=LIMIT)
            entry["exit"] = done.returncode
        out = done.stdout.decode().strip()
        base = Path(os.path.realpath(out))
    if not private(base / "x"):
        sys.exit(f"no private scratch for store tests: {base}")
    path = Path(tempfile.mkdtemp(prefix="mutation-tmp.", dir=base))
    atexit.register(shutil.rmtree, path, True)
    return path


def copy_tree(directory):
    """One scratch tree, so that mutants can be compiled side by side."""
    (directory / "odin").mkdir(parents=True)
    for package in PACKAGES:
        shutil.copytree(ROOT / "odin" / package, directory / "odin" / package)
    (directory / "vendor").symlink_to(ROOT / "vendor")


def command(record, tree, tmp, log, cmd, tests=()):
    env = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    with record.command(cmd, tests) as entry:
        result = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT)
        entry["exit"] = result.returncode
    out = (result.stdout + result.stderr).decode("utf-8", "replace")
    (tree / f"{log}.log").write_text(f"$ {' '.join(cmd)}\n{out}\n[exit {result.returncode}]\n")
    return result.returncode, out


def build_tests(record, tree, tmp, label):
    """One test binary of the tree. A build that fails is never a detection."""
    out = tree / label
    code, text = command(record, tree, tmp, f"{label}.build", [
        "odin", "build", str(tree / "odin" / HOST), "-build-mode:test", *check_modes.plain(),
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{out}"])
    assert code == 0, (label, "did not build", text[-6000:])
    return out


def run_tests(record, tree, tmp, label, binary, names=()):
    cmd = [str(binary)]
    if names:
        cmd.append("-tests:" + ",".join(f"{HOST}.{name}" for name in names))
    return command(record, tree, tmp, label, cmd, names)


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: mutations.py <new scratch directory>")
    root = Path(sys.argv[1]).resolve()
    root.mkdir(parents=True)
    with job_record.recording("matrix-mutations", root / "jobs.json") as record:
        controls(record, root)


def controls(record, root):
    clean = root / "clean"
    copy_tree(clean)
    tmp = scratch_tmp(record, clean)
    binary = build_tests(record, clean, tmp, "clean")
    code, out = run_tests(record, clean, tmp, "clean", binary)
    assert code == 0 and "successful" in out, out[-6000:]
    # Every named control test exists and passes unedited.
    named = sorted({mutant[5] for mutant in MUTANTS})
    code, out = run_tests(record, clean, tmp, "clean-named", binary, named)
    assert code == 0 and re.search(rf"Finished {len(named)} tests?\b", out), (named, code, out[-6000:])
    print("ok   clean", flush=True)

    def one(mutant):
        label, package, leaf, original, changed, test = mutant
        with record.job(label, "edited", [test]):
            tree = root / label
            copy_tree(tree)
            path = tree / "odin" / package / leaf
            source = path.read_text()
            assert source.count(original) == 1, (label, source.count(original))
            path.write_text(source.replace(original, changed))
            tmp = scratch_tmp(record, tree)
            binary = build_tests(record, tree, tmp, f"{label}-tests")
            code, out = run_tests(record, tree, tmp, label, binary, [test])
        assert code != 0 and re.search(r"Finished 1 test\b", out), (label, code, out[-6000:])
        print(f"ok   mutant {label} rejected by {test}", flush=True)

    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(one, MUTANTS))

if __name__ == "__main__":
    main()
