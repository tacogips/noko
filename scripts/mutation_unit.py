"""The unit check of the mutation drivers.

One test binary is built per package, source state and compile mode, and the
tests are selected when it runs. A clean binary is keyed by the bytes it was
built from, so it never serves an edited copy.

The result is 0 for the exact green run, 1 when exactly the named test failed
and every other selected test passed, and 2 for anything else. A result 2
starts its text with "BUILD FAILED", which every driver refuses for a control.
"""
import hashlib
from pathlib import Path
import re
import shutil
import subprocess
import threading

import check_modes

TIMEOUT = 1800
INVALID = "BUILD FAILED unit control is not usable: "
# What a staged build can read.
SOURCES = ("odin", "examples", "scripts")
FLAGS = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
         "-define:ODIN_TEST_LOG_STATE_CHANGES=true", "-define:ODIN_TEST_FANCY=false"]

_COLOUR = re.compile(r"\x1b\[[0-9;]*m")
_STATE = re.compile(r"Test #\d+ (\S+) changed state to (Successful|Failed)\.")

_guard = threading.Lock()
_builds = {}  # key -> (lock, [binary or None, build log])


def judge(code, text, package, tests, failing):
    """(result, text) of one run of the tests of `package`."""
    plain = _COLOUR.sub("", text)

    def invalid(why):
        return 2, INVALID + why + "\n" + text

    if "Memory failure in" in plain:
        return invalid("memory diagnostics")
    if "No test found for the name" in plain or "No tests to run" in plain:
        return invalid("a selected test is missing")
    want = sorted("%s.%s" % (package, test) for test in tests)
    states = _STATE.findall(plain)
    if sorted(name for name, _ in states) != want:
        return invalid("the tests that ran are not the selected ones")
    if not re.search(r"Finished %d test%s in " % (len(want), "" if len(want) == 1 else "s"), plain):
        return invalid("the count of finished tests is not %d" % len(want))
    failed = {name for name, state in states if state == "Failed"}
    if not failed and code == 0:
        return 0, text
    if failed == {"%s.%s" % (package, failing)} and code > 0:
        return 1, text
    return invalid("exit %d with failed tests %r" % (code, sorted(failed)))


def _state(copy):
    digest = hashlib.sha256()
    for part in SOURCES:
        for path in sorted((copy / part).rglob("*")):
            if path.is_file() and "__pycache__" not in path.parts:
                digest.update(b"%s\0%d\0" % (str(path.relative_to(copy)).encode(), path.stat().st_size))
                digest.update(path.read_bytes())
    return digest.hexdigest()


def _build(copy, folder, run):
    """The test binary of odin/<folder> for the sources of `copy`, built once.
    It is built in a snapshot that outlives the copy."""
    mode = check_modes.plain()
    key = hashlib.sha256(repr((folder, mode, _state(copy))).encode()).hexdigest()[:24]
    home = copy.parent / "unit-bins" / key
    with _guard:
        lock, built = _builds.setdefault(str(home), (threading.Lock(), []))
    with lock:
        if not built:
            home.mkdir(parents=True)
            for part in SOURCES:
                if (copy / part).is_dir():
                    shutil.copytree(copy / part, home / part, ignore=shutil.ignore_patterns("__pycache__"))
            (home / "vendor").symlink_to((copy / "vendor").resolve())
            binary = home / "tests"
            try:
                done = run(["odin", "build", str(home / "odin" / folder), "-build-mode:test", *mode, *FLAGS,
                            "-out:" + str(binary)], cwd=home, capture_output=True, text=True, timeout=TIMEOUT)
                built.extend([binary if done.returncode == 0 else None, done.stdout + done.stderr])
            except subprocess.TimeoutExpired:
                built.extend([None, "the build timed out"])
        return built[0], built[1]


def unit(folder, package, tests, failing=None, run=subprocess.run):
    """A check of the tests `tests` of package `package` in odin/<folder>. A
    mutant must fail `failing`, which defaults to the only selected test."""
    if failing is None:
        if len(tests) != 1:
            raise ValueError("name the failing test of %r" % (tests,))
        failing = tests[0]

    def check(copy):
        binary, log = _build(copy, folder, run)
        if binary is None:
            return 2, INVALID + "the build failed\n" + log
        fixture = copy / ("fixture-" + folder.replace("/", "-"))
        (fixture / ".raven").mkdir(parents=True, exist_ok=True)
        names = ",".join("%s.%s" % (package, test) for test in tests)
        try:
            done = run([str(binary), "-tests:" + names], cwd=fixture, capture_output=True, text=True, timeout=TIMEOUT)
        except subprocess.TimeoutExpired:
            return 2, INVALID + "the tests timed out"
        return judge(done.returncode, done.stdout + done.stderr, package, tests, failing)
    return check
