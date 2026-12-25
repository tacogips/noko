"""Mutation controls for `noko web`: each seeded defect builds and makes
exactly its named cases or tests fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import subprocess
import sys

import check

MUTANTS = {
    "address": ("CONNECTOR_MUTANT=address_unchecked", ["address_refused", "redirect_private"]),
    "one_more_hop": ("WEB_MUTANT=one_more_hop", ["redirect_limit"]),
    "inflate_unbounded": ("WEB_MUTANT=inflate_unbounded", ["sizes"]),
    "header_ignored": ("WEB_MUTANT=header_ignored", ["charsets"]),
    "unmarked": ("WEB_MUTANT=unmarked", ["page"]),
}
# Every case that runs the driver; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "shipped"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:{MUTANTS[name][0]}"] if name else []
    subprocess.run(["odin", "build", str(check.HERE / "driver"), "-vet", "-o:none", f"-out:{out}", *define],
                   cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def script_kept(directory):
    """The package tests with script text written: exactly the two tests that hold scripts fail."""
    fixture = directory / "script-kept"
    fixture.mkdir(mode=0o700)
    result = subprocess.run(
        ["odin", "test", str(check.ROOT / "odin/connectors/web"), "-vet", "-o:none", "-define:WEB_MUTANT=script_kept",
         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{fixture / 'tests'}"],
        cwd=fixture, capture_output=True, timeout=check.PROCESS_LIMIT)
    out = (result.stdout + result.stderr).decode(errors="replace")
    check.require("Finished 16 tests" in out, out[-3000:])
    failed = sorted(set(re.findall(r"^ - connector_web\.(\w+)", out, re.M)))
    check.equal(failed, ["html_fixture", "html_hidden"], "mutant script_kept")
    check.require(result.returncode != 0, "mutant script_kept passed")
    print("mutant script_kept failed html_fixture and html_hidden only", flush=True)


def main():
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES)

    failed = run("", "clean-before")
    check.require(not failed, f"clean run failed: {failed}")
    for name, (_, cases) in MUTANTS.items():
        failed = run(name, name)
        check.require(sorted(failed) == cases, f"mutant {name} failed {sorted(failed)}, expected only {cases}: {failed}")
        print(f"mutant {name} failed {', '.join(cases)} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")
    script_kept(directory)


if __name__ == "__main__":
    main()
