"""The native runhost suite in the selected compile modes (scripts/check_modes.py), at most NOKO_CHECK_WORKERS at once.

usage, from the checkout root inside `raven builds run`: python -B tests/runhost_native.py

This script owns the whole runhost suite: no other check runs all of it. Each
mode builds one test binary in the run directory and runs it in a new private
directory with an empty .raven. The finished test names must be exactly the
@(test) procedures of the sources, less the three that only the crash-driver
build has (verify:progress-cuts runs those). See
docs/migration/noko-parallel-checks.md.
"""

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests/parallel"))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import native_tests  # noqa: E402
import pool  # noqa: E402

# The tests that exist only with RUNHOST_DRIVER=true (cuts_darwin_test.odin).
DRIVER_ONLY = frozenset({
    "runhost.cut_op_names_cover_every_operation",
    "runhost.cut_clock_apply_handles_every_binding_state",
    "runhost.cut_origin_before_never_invents_a_start",
})
# A @(test) line, then comments or further attributes, then the procedure.
_ATTRIBUTE = re.compile(r"^[ \t]*@\(test\)", re.M)
_TEST = re.compile(r"^[ \t]*@\(test\)(?:\s|//[^\n]*\n|@\([^)\n]*\))*(\w+)\s*::\s*proc\b", re.M)


def modes():
    return check_modes.select(("none", "speed"))


def build(package, work, mode):
    flags = [
        "odin", "build", str(package), "-build-mode:test", "-vet", f"-o:{mode}",
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", native_tests.STATE_LOG,
    ]
    # No test can observe a power loss, so the default run's unoptimized build
    # does without the device flush. The release run always has it.
    if mode == "none" and not check_modes.release():
        flags.append("-define:NOKO_TEST_FULL_FLUSH=false")
    return [*flags, f"-out:{work}/{mode}"]


def run(work, mode):
    return [f"{work}/{mode}"]


def source_names(paths, package="runhost"):
    """package.name of every @(test) procedure of these source files. A @(test)
    with no procedure name after it, or a name seen twice, is an error."""
    names = []
    for path in paths:
        text = Path(path).read_text()
        found = _TEST.findall(text)
        if len(found) != len(_ATTRIBUTE.findall(text)):
            raise native_tests.Rejected(f"{path}: a @(test) has no procedure name")
        names += [f"{package}.{name}" for name in found]
    repeated = sorted({name for name in names if names.count(name) > 1})
    if repeated:
        raise native_tests.Rejected(f"repeated test names: {repeated}")
    return names


def expected_names(package):
    """What the ordinary build of the package must run."""
    found = set(source_names(sorted(Path(package).glob("*.odin")), Path(package).name))
    gone = sorted(DRIVER_ONLY - found)
    if gone:
        raise native_tests.Rejected(f"driver-only tests no longer in the sources: {gone}")
    return found - DRIVER_ONLY


def verdict(code, output, names):
    """0 when the run was complete and successful and finished exactly names."""
    try:
        native_tests.complete(code, output)
        ended = {name for name, _ in native_tests.results(output)[1]}
        if ended != set(names):
            raise native_tests.Rejected(
                f"missing: {sorted(set(names) - ended)}\nunexpected: {sorted(ended - set(names))}")
    except native_tests.Rejected as error:
        pool.line(f"runhost-native: {str(error).splitlines()[0]}")
        for extra in str(error).splitlines()[1:]:
            pool.line(extra)
        return 1
    return 0


def suite(package, work, mode):
    def action():
        fixture = Path(tempfile.mkdtemp(prefix="runhost-fixture.", dir=work))
        (fixture / ".raven").mkdir()
        names = expected_names(package)
        status = pool.call(build(package, work, mode), cwd=fixture)
        if status:
            return pool.exit_status(status)
        log = Path(work) / f"runhost-{mode}.log"
        with log.open("w") as stream:
            status = pool.call(run(work, mode), cwd=fixture, stdout=stream, stderr=subprocess.STDOUT)
        output = log.read_text(errors="replace")
        pool.line(output, end="")
        judged = verdict(status, output, names)
        return pool.exit_status(status) or judged

    return pool.Job(f"runhost native -o:{mode}", action)


def main():
    work = os.environ.get("RAVEN_RUN_DIR", "")
    if not os.path.isabs(work) or not os.path.isdir(work) or Path.cwd().resolve() != ROOT:
        print("runhost-native: run from the checkout root inside a Raven run", file=sys.stderr)
        return 2
    package = ROOT / "odin/runhost"
    logs = Path(tempfile.mkdtemp(prefix="runhost-native.", dir=work))
    with pool.Control() as control:
        result = pool.run_jobs(
            [suite(package, work, mode) for mode in modes()], pool.worker_count(), control,
            logs=logs, emit=lambda line: pool.line(f"runhost-native: {line}"),
        )
    return result.status


if __name__ == "__main__":
    sys.exit(main())
