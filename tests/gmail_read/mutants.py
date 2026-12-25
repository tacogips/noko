"""Mutation controls for Gmail reads with a sign-in: each seeded defect builds
and makes exactly its named cases fail; a clean run comes before and after.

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
    "renew_never": {
        "budget": "budget/refused-detail/renewal",
        "lease_moves_in_check": "lease_moves_in_check/refused-list/renewal",
        "rejected_token": "rejected_token/profile/renewal",
        "rejected_twice": "rejected_twice/profile/requests",
        "renewal_during_list": "renewal_during_list/refused-list/renewal",
    },
    "renew_forbidden": {"forbidden_kinds": "forbidden_kinds/accessNotConfigured/requests"},
    "mailbox_unbound": {
        "mailbox_changes_in_page": "mailbox_changes_in_page/second-page/stored",
        "other_mailbox": "other_mailbox/next-run/mail-read",
    },
    "short_attachment_id": {"long_ids": "long_ids/long-attachment-id/refused"},
    "save_replaces": {"save_file": "save_file/existing-target/replaced"},
    "lease_unchecked": {"lease_moves_in_check": "lease_moves_in_check/unproved-page/used"},
    "echo_passed": {
        "echoed_token": "echoed_token/plain-snippet/printed",
        "folded_mailbox_echo": "folded_mailbox_echo/address/stored",
        "folded_mime_echo": "folded_mime_echo/type/stored",
    },
    "depth_masked": {"mime_depth": "mime_depth/seven-levels/shortened"},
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
