"""Mutation controls for `noko gdocs`: each seeded defect builds and makes exactly
its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import check

MUTANTS = {
    "raw_segment": "routes",
    "retry_twice": "renewed",
    "cursor_lost": "pages",
    "raw_token_only": "echo",
    "binary_shown": "show",
    "always_replace": "save",
}
def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GDOCS_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/google_docs/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def control(directory, table, cases):
    """A clean run, each mutant of table failing exactly its case, a clean run."""
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *table]
    chosen = [f.__name__ for f in cases if f.__name__ != "shipped"]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, chosen, cases)

    failed = run("", "clean-before")
    check.require(not failed, f"clean run failed: {failed}")
    for name, case in table.items():
        failed = run(name, name)
        check.require(sorted(failed) == [case],
                      f"mutant {name} failed {sorted(failed)}, expected only {case}: {failed}")
        print(f"mutant {name} failed {case} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")


def main():
    control(Path(sys.argv[1]).resolve(), MUTANTS, check.CASES)


if __name__ == "__main__":
    main()
