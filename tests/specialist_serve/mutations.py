"""Source mutation controls of verify:specialist-serve.

Copies the two packages into a scratch tree, shows that the clean tree passes,
then applies one replacement at a time. Each mutant must compile and fail the
named test.

Usage: mutations.py <new scratch directory>
"""
import atexit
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
MUTANTS = (
    ("settle_started", "specialist", "specialist.odin",
     "state == .Cancel_Requested && !started", "state == .Cancel_Requested", "only_unstarted_cancels_settle"),
    ("ignore_change", "specialist", "service.odin",
     "if !retry && change == s.change", "if !retry", "service_passes_follow_the_mark"),
    ("same_job_again", "specialisthost", "service_darwin.odin",
     "t.task_id>?1", "t.task_id>=?1", "next_job_follows_id_order"),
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


def run_tests(tree, tmp, package, label, name=None):
    cmd = ["odin", "test", str(tree / "odin" / package), *check_modes.plain(),
           "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{tree}/{label}"]
    if name:
        cmd.append(f"-define:ODIN_TEST_NAMES={package}.{name}")
    env = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    result = subprocess.run(cmd, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT)
    out = (result.stdout + result.stderr).decode("utf-8", "replace")
    (tree / f"{label}.log").write_text(f"$ {' '.join(cmd)}\n{out}\n[exit {result.returncode}]\n")
    return result.returncode, out


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: mutations.py <new scratch directory>")
    tree = Path(sys.argv[1]).resolve()
    (tree / "odin").mkdir(parents=True)
    for package in ("specialist", "specialisthost"):
        shutil.copytree(ROOT / "odin" / package, tree / "odin" / package)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    tmp = scratch_tmp(tree)

    for package in ("specialist", "specialisthost"):
        code, out = run_tests(tree, tmp, package, f"clean-{package}")
        assert code == 0 and "successful" in out, out[-6000:]
        print(f"ok   clean {package}", flush=True)

    for label, package, leaf, original, changed, test in MUTANTS:
        path = tree / "odin" / package / leaf
        source = path.read_text()
        assert source.count(original) == 1, (label, source.count(original))
        path.write_text(source.replace(original, changed))
        try:
            code, out = run_tests(tree, tmp, package, label, test)
        finally:
            path.write_text(source)
        assert code != 0 and re.search(r"Finished 1 test\b", out), (label, code, out[-6000:])
        print(f"ok   mutant {label} rejected by {test}", flush=True)


if __name__ == "__main__":
    main()
