"""Mutation controls for the writes of `noko notion`: each seeded defect builds
and makes exactly its cases fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import cases
from cases import base

MUTANTS = {
    "write_repeated": ["limited", "outcomes", "stops", "upload"],
    "grant_unchecked": ["permission"],
    "rest_lost": ["changed_siblings", "nesting", "stops"],
    "list_long": ["large", "nesting", "stops"],
    "folder_open": ["attachments", "files"],
    "partial_hidden": ["changed_siblings", "echo", "paths", "stops", "two_tokens"],
}
# Every case that runs the driver; the shipped noko takes no define.
CASES = [f.__name__ for f in cases.CASES if f.__name__ != "shipped"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:NOTION_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(cases.ROOT / "tests/notion_read/driver"), "-vet", "-o:none", f"-out:{out}",
                    *define], cwd=cases.ROOT, check=True, timeout=cases.PROCESS_LIMIT)
    return out


def main():
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return cases.run_cases(drivers[name], drivers[name], directory / label, CASES)

    failed = run("", "clean-before")
    base.require(not failed, f"clean run failed: {failed}")
    for name, expected in MUTANTS.items():
        failed = run(name, name)
        base.require(sorted(failed) == expected, f"mutant {name} failed {sorted(failed)}, expected {expected}: {failed}")
        print(f"mutant {name} failed {expected} only", flush=True)
    failed = run("", "clean-after")
    base.require(not failed, f"clean run failed: {failed}")


if __name__ == "__main__":
    main()
