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
import check_modes  # noqa: E402

LIMIT = 1800
WORKERS = 3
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


def scratch_tmp(tree):
    """TMPDIR for the store tests: below the tree, else below the per-user
    temporary directory."""
    base = tree
    if not private(base / "x"):
        out = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                             stdin=subprocess.DEVNULL, timeout=LIMIT).stdout.decode().strip()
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


def run_tests(tree, tmp, label, name=None):
    cmd = ["odin", "test", str(tree / "odin" / HOST), *check_modes.plain(),
           "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{tree}/{label}"]
    if name:
        cmd.append(f"-define:ODIN_TEST_NAMES=specialisthost.{name}")
    env = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    result = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT)
    out = (result.stdout + result.stderr).decode("utf-8", "replace")
    (tree / f"{label}.log").write_text(f"$ {' '.join(cmd)}\n{out}\n[exit {result.returncode}]\n")
    return result.returncode, out


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: mutations.py <new scratch directory>")
    root = Path(sys.argv[1]).resolve()
    root.mkdir(parents=True)
    clean = root / "clean"
    copy_tree(clean)
    tmp = scratch_tmp(clean)
    code, out = run_tests(clean, tmp, "clean")
    assert code == 0 and "successful" in out, out[-6000:]
    print("ok   clean", flush=True)

    def one(mutant):
        label, package, leaf, original, changed, test = mutant
        tree = root / label
        copy_tree(tree)
        path = tree / "odin" / package / leaf
        source = path.read_text()
        assert source.count(original) == 1, (label, source.count(original))
        path.write_text(source.replace(original, changed))
        code, out = run_tests(tree, scratch_tmp(tree), label, test)
        assert code != 0 and re.search(r"Finished 1 test\b", out), (label, code, out[-6000:])
        print(f"ok   mutant {label} rejected by {test}", flush=True)

    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(one, MUTANTS))


if __name__ == "__main__":
    main()
