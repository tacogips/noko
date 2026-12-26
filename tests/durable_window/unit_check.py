#!/usr/bin/env python3
"""Counted unit tests of the durable window host.

usage: python -B tests/durable_window/unit_check.py WORK_DIR [--debug-only]

--debug-only runs the -o:none mode alone, for the quick edit check.

Every @(test) in the window test files of runstate, runhost, runstore and
flowplan/local is found by scanning the sources, so a test cannot be added or
dropped without this gate noticing. The count of each package is fixed below.
Each package runs once by exact name list in debug (-o:none) and in -o:speed with
one test thread, fatal bad memory and -vet. A run counts only with exit status 0
and one complete report of exactly that many successful tests; controls() holds
the reader to that before anything is built.
"""
import re
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

try:
    from test_completion import problem
except ModuleNotFoundError as absent:
    # Only the shared reader being absent takes the reader of the command checks.
    if absent.name != "test_completion":
        raise
    sys.path.append(str(Path(__file__).resolve().parents[2] / "tests/command_steps"))
    from names import completed

    def problem(output, expected, status):
        """Why this run does not count, or None."""
        if status != 0:
            return f"exit status {status}"
        if not completed(output, expected):
            return f"no single complete report of {expected} successful tests"
        return None

ROOT = Path(__file__).resolve().parents[2]
# package directory, Odin package name, count of window tests
PACKAGES = (
    ("odin/runstate", "runstate", 14),
    ("odin/runhost", "runhost", 50),
    ("odin/runstore", "runstore", 11),
    ("odin/flowplan/local", "local", 10),
)
PROC = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\s*::\s*proc\(t: \^testing\.T\)")


def names_of(package, pkg_name):
    names = []
    for path in sorted((ROOT / package).glob("window*_test.odin")):
        lines = path.read_text().splitlines()
        for i, line in enumerate(lines):
            if line.strip() != "@(test)":
                continue
            m = PROC.match(lines[i + 1]) if i + 1 < len(lines) else None
            if not m:
                sys.exit(f"unit_check: {path.name}:{i + 1}: @(test) without a test procedure")
            names.append(f"{pkg_name}.{m.group(1)}")
    return names


SUCCESS = "Finished 3 tests in 1.5ms. All tests were successful."
# Output of exit status 0 that must not count as three successful tests.
REFUSED = (
    ("quoted", f'[INFO ] expected "{SUCCESS}"\n'),
    ("cut", "Finished 3 tests in 1.5ms.\n"),
    ("conflicting", f"{SUCCESS}\nFinished 4 tests in 1.5ms. All tests were successful.\n"),
    ("duplicate", f"{SUCCESS}\n{SUCCESS}\n"),
    ("failed", "Finished 3 tests in 1.5ms. 1 test failed.\n"),
    ("short", "Finished 2 tests in 1.5ms. All tests were successful.\n"),
    ("empty", ""),
)


def controls():
    for what, output in REFUSED:
        if problem(output, 3, 0) is None:
            sys.exit(f"unit_check: the {what} report was accepted")
    if problem(f"{SUCCESS}\n", 3, 1) is None:
        sys.exit("unit_check: a failed exit was accepted")
    if problem(f"\x1b[32m{SUCCESS}\x1b[0m\n", 3, 0) is not None:
        sys.exit("unit_check: a coloured success was refused")


def main():
    if len(sys.argv) not in (2, 3) or sys.argv[2:] not in ([], ["--debug-only"]):
        sys.exit("usage: unit_check.py WORK_DIR [--debug-only]")
    modes = ("none",) if sys.argv[2:] else check_modes.select(("none", "speed"))
    controls()
    work = Path(sys.argv[1]).resolve()
    work.mkdir(parents=True, exist_ok=True)
    for package, pkg_name, expected in PACKAGES:
        names = names_of(package, pkg_name)
        if len(names) != expected or len(set(names)) != expected:
            sys.exit(f"unit_check: {package} has {len(names)} window tests, expected {expected}")
        for mode in modes:
            fixture = Path(tempfile.mkdtemp(prefix="window-unit-", dir=work))
            (fixture / ".raven").mkdir()
            out = work / f"{pkg_name}-window-{mode}"
            cmd = ["odin", "test", str((ROOT / package).resolve()), "-vet", f"-o:{mode}",
                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                   f"-define:ODIN_TEST_NAMES={','.join(names)}", f"-out:{out}"]
            r = subprocess.run(cmd, cwd=fixture, capture_output=True, text=True)
            log = r.stdout + r.stderr
            sys.stdout.write(log)
            refusal = problem(log, expected, r.returncode)
            if refusal:
                sys.exit(f"unit_check: {package} {mode} failed: {refusal}")
            print(f"unit_check ok {package} {mode} {expected} tests")


main()
