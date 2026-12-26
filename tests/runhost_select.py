"""One named group of odin/runhost tests, for a task that is about them.

usage, from the checkout root inside `raven builds run`:
    python -B tests/runhost_select.py GROUP MODE OUT

The whole suite belongs to tests/runhost_native.py; a task repeats only the files
it is about, with the real device flush. Every file of a group states how many
tests it has, so a group cannot silently shrink or grow. Builds OUT, runs it in a
new directory with an empty .raven, and requires exactly the tests of the files.
Exit 2 for a wrong usage or group, 1 for a failure.
"""

import os
import subprocess
import sys
import tempfile
from pathlib import Path

import native_tests
import runhost_native
import check_modes  # found on the path that runhost_native sets

PACKAGE = runhost_native.ROOT / "odin/runhost"
GROUPS = {
    "launch-profiles": {
        "profile_test": 11, "profile_route_test": 7, "profile_workdir_test": 2,
        "profile_history_read_test": 2, "access_rule_test": 6, "step_grant_test": 8,
    },
    "model-switch": {"model_test": 7, "model_review_test": 1, "model_reply_darwin_test": 2},
    "durable-plan": {
        "admit_test": 2, "admission_input_test": 3, "binding_plan_test": 3, "plan_decide_test": 4,
        "plan_reads_darwin_test": 10, "question_pin_test": 2, "pin_final_darwin_test": 1,
    },
    "durable-routes": {"http_host_test": 21, "step_authority_darwin_test": 1},
    "answer-cross": {
        "control_test": 4, "instance_cancel_darwin_test": 10, "wait_parse_test": 4,
        "cancel_release_darwin_test": 2,
    },
}


def names_of(files, package=PACKAGE):
    """The tests of these files, each file with exactly its stated count."""
    names = []
    for stem, count in files.items():
        path = Path(package) / f"{stem}.odin"
        if not path.is_file():
            raise native_tests.Rejected(f"no such file: {path}")
        found = runhost_native.source_names([path], Path(package).name)
        if len(found) != count:
            raise native_tests.Rejected(f"{path.name}: {len(found)} tests, {count} stated")
        names += found
    return native_tests.selection(names)


def commands(mode, out):
    """The build argv and the run argv without the names."""
    build = [
        "odin", "build", str(PACKAGE), "-build-mode:test", "-vet", f"-o:{mode}",
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", native_tests.STATE_LOG,
        f"-out:{out}",
    ]
    return build, [str(out)]


def main(argv):
    work = os.environ.get("RAVEN_RUN_DIR", "")
    if len(argv) != 3 or argv[0] not in GROUPS or argv[1] not in check_modes.select(("none", "speed")):
        print(__doc__, file=sys.stderr)
        return 2
    group, mode, out = argv[0], argv[1], Path(argv[2]).resolve()
    if not os.path.isabs(work) or not os.path.isdir(work) or Path.cwd().resolve() != runhost_native.ROOT:
        print("runhost-select: run from the checkout root inside a Raven run", file=sys.stderr)
        return 2
    try:
        names = names_of(GROUPS[group])
        native_tests.controls(names)
        fixture = Path(tempfile.mkdtemp(prefix=f"runhost-{group}.", dir=work))
        (fixture / ".raven").mkdir()
        build, run = commands(mode, out)
        status = subprocess.run(build, cwd=fixture, stdin=subprocess.DEVNULL, timeout=native_tests.LIMIT).returncode
        if status:
            return 1
        result = subprocess.run([*run, "-tests:" + ",".join(names)], cwd=fixture, stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=native_tests.LIMIT)
        output = result.stdout.decode(errors="replace")
        print(output, end="", flush=True)
        native_tests.exact(names, result.returncode, output)
    except (native_tests.Rejected, subprocess.TimeoutExpired) as error:
        print(f"runhost-select {group}: {error}", file=sys.stderr)
        return 1
    print(f"runhost-select {group} -o:{mode}: {len(names)} tests passed")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
