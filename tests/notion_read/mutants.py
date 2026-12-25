"""Mutation controls for `noko notion`: each seeded defect builds and makes
exactly its case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import check

MUTANTS = {
    "block_unchecked": "download_refused",
    "cursor_dropped": "find_child",
    "echo_kept": "redaction",
    "read_once": "rate_limits",
    "rejected_forgotten": "unauthorized",
}
# Every case that runs the driver; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "shipped"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:NOTION_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.HERE / "driver"), "-vet", "-o:none", f"-out:{out}", *define],
                   cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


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
    for name, case in MUTANTS.items():
        failed = run(name, name)
        check.require(sorted(failed) == [case], f"mutant {name} failed {sorted(failed)}, expected only {case}: {failed}")
        print(f"mutant {name} failed {case} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")


if __name__ == "__main__":
    main()
