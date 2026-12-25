"""Mutation controls for Gmail reads with a sign-in: each seeded defect builds
and makes exactly its named cases fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import check

MUTANTS = {
    "renew_never": ["budget", "lease_moves_in_check", "rejected_token", "rejected_twice", "renewal_during_list"],
    "renew_forbidden": ["forbidden_kinds"],
    "mailbox_unbound": ["mailbox_changes_in_page", "other_mailbox"],
    "short_attachment_id": ["long_ids"],
    "save_replaces": ["save_file"],
    "lease_unchecked": ["lease_moves_in_check"],
    "echo_passed": ["echoed_token", "folded_mailbox_echo", "folded_mime_echo"],
    "depth_masked": ["mime_depth"],
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_cli"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GMAIL_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/gmail_read/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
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
    for name, cases in MUTANTS.items():
        failed = run(name, name)
        check.require(sorted(failed) == cases,
                      f"mutant {name} failed {sorted(failed)}, expected only {cases}: {failed}")
        print(f"mutant {name} failed {cases} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")


if __name__ == "__main__":
    main()
