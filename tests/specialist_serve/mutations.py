"""Source mutation controls of verify:specialist-serve.

Copies the two packages into a scratch tree, shows that the clean tree passes,
then applies one replacement at a time. Each mutant must compile, and the named
test selected alone from its binary must be recorded as Failed.

Usage: mutations.py <new scratch directory>
"""
import atexit
import os
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
import mutant_tests  # noqa: E402
import verdicts  # noqa: E402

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


def run(argv, cwd, env, log):
    result = subprocess.run(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=LIMIT)
    out = (result.stdout + result.stderr).decode("utf-8", "replace")
    with log.open("a") as kept:
        kept.write(f"$ {' '.join(map(str, argv))}\n{out}\n[exit {result.returncode}]\n")
    return result.returncode, out


def run_clean(tree, env, package):
    """The whole suite of one unmutated package."""
    argv = ["odin", "test", str(tree / "odin" / package), *check_modes.plain(),
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{tree}/clean-{package}"]
    return run(argv, tree, env, tree / f"clean-{package}.log")


def main():
    verdicts.refuse_optimized()
    if len(sys.argv) != 2:
        sys.exit("usage: mutations.py <new scratch directory>")
    broken = mutant_tests.controls()
    if broken:
        sys.exit(f"mutant verdict controls: {broken}")
    if not fault_controls.wanted("verify:specialist-serve", [
        (label, ROOT / "odin" / package / leaf, original)
        for label, package, leaf, original, _, _ in MUTANTS
        ]):
        return
    tree = Path(sys.argv[1]).resolve()
    (tree / "odin").mkdir(parents=True)
    for package in ("specialist", "specialisthost"):
        shutil.copytree(ROOT / "odin" / package, tree / "odin" / package)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    tmp = scratch_tmp(tree)
    env = dict(os.environ, TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))

    for package in ("specialist", "specialisthost"):
        code, out = run_clean(tree, env, package)
        verdicts.succeeded(f"clean {package}", code, out, "successful")
        print(f"ok   clean {package}", flush=True)

    log = [tree / "mutants.log"]
    mutants = mutant_tests.Mutants(lambda argv, cwd: run(argv, cwd, env, log[0]))
    for label, package, leaf, original, changed, test in MUTANTS:
        path = tree / "odin" / package / leaf
        source = verdicts.replace_once(path, original, changed, label)
        log[0] = tree / f"{label}.log"
        try:
            mutants.kill(label, tree, package, f"{package}.{test}", tree / label)
        finally:
            path.write_text(source)
        print(f"ok   mutant {label} rejected by {test}", flush=True)


if __name__ == "__main__":
    main()
