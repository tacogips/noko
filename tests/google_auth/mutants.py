"""Mutation controls for Google sign-in: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after.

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
    "state_unchecked": {"wrong_state": "wrong_state/other-state/accepted"},
    "store_blind": {
        "two_sign_ins": "two_sign_ins/second/overwrote",
        "reverse_order_sign_ins": "reverse_order_sign_ins/late-window/overwrote",
        "unidentified_records": "unidentified_records/consent/overwrote",
    },
    "scopes_requested": {"partial_grant": "partial_grant/docs-refused/stored-as-asked"},
    "network_rejects": {"refresh_outcomes": "refresh_outcomes/closed/rejected"},
    "revoke_forgets": {"revoke_unreachable": "revoke_unreachable/503/revoked"},
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_cli"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GOOGLE_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/google_auth/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    evidence.self_test()
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES)

    evidence.expect("none, before", run("", "clean-before"), {})
    for name, expected in MUTANTS.items():
        evidence.expect(name, run(name, name), expected)
        print(f"mutant {name} observed in {sorted(expected)} only", flush=True)
    evidence.expect("none, after", run("", "clean-after"), {})


if __name__ == "__main__":
    main()
