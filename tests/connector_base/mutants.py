"""Mutation controls for the connector base: each seeded defect builds and
makes exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import subprocess
import sys

import check

sys.path.append(str(check.ROOT / "scripts"))
import check_modes  # noqa: E402

MUTANTS = {
    "credential_follows": "redirect_credential",
    "address_unchecked": "address_refused",
    "no_reread": "single_refresh",
    "retry_unsafe": "retry_table",
    "revoke_lost": "revoke",
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_gmail_denied"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:CONNECTOR_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.HERE / "driver"), *check_modes.plain(), "-vet", f"-out:{out}", *define],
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
        check.require(sorted(failed) == [case],
                      f"mutant {name} failed {sorted(failed)}, expected only {case}: {failed}")
        print(f"mutant {name} failed {case} only", flush=True)
    failed = run("", "clean-after")
    check.require(not failed, f"clean run failed: {failed}")


if __name__ == "__main__":
    main()
