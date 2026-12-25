"""Mutation controls for `noko gdocs`: each seeded defect builds and makes exactly
its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import check
import evidence

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "raw_segment": {"routes": "routes/values-get-slash/path"},
    "retry_twice": {"renewed": "renewed/always-refused/requests"},
    "cursor_lost": {"pages": "pages/page-limit/cursor"},
    "raw_token_only": {"echo": "echo/escaped-value/printed"},
    "binary_shown": {"show": "show/binary/printed"},
    "always_replace": {"save": "save/existing-target/replaced"},
}


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GDOCS_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/google_docs/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def control(directory, table, cases):
    """A clean run, each mutant of table observed exactly as it states, a clean run."""
    evidence.self_test()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *table]
    chosen = [f.__name__ for f in cases if f.__name__ != "shipped"]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, chosen, cases)

    evidence.expect("none, before", run("", "clean-before"), {})
    for name, expected in table.items():
        evidence.expect(name, run(name, name), expected)
        print(f"mutant {name} observed in {sorted(expected)} only", flush=True)
    evidence.expect("none, after", run("", "clean-after"), {})


def main():
    control(Path(sys.argv[1]).resolve(), MUTANTS, check.CASES)


if __name__ == "__main__":
    main()
