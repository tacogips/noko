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


def long_ids_stub():
    """long_ids against stubbed runs: only the refusal of the long id credits
    short_attachment_id. No process, file or socket."""
    paths = [check.PROFILE_TARGET, check.list_target(check.QUERY), check.detail_target("m1")]

    class Stub:
        def __init__(self, status, code, asked):
            self.ran, self.asked, self.mail = (code, check.status_line(status), ""), asked, check.Mail()

        def put(self):
            pass

        def observe(self, *args):
            return self.ran

        def paths(self):
            return self.asked

    def observed(status, code=5, asked=paths):
        return evidence.run([check.long_ids], lambda name: Stub(status, code, asked), lambda *_, **__: None)

    evidence.expect("short_attachment_id", observed("bad_response"), MUTANTS["short_attachment_id"])
    for what, status, code, asked in (
            ("a lost detail", "transport", 5, paths), ("a slow detail", "timeout", 5, paths),
            ("another exit", "bad_response", 3, paths), ("no detail request", "bad_response", 5, paths[:2]),
            ("a further request", "bad_response", 5, paths + [check.PROFILE_TARGET]),
            ("another order", "bad_response", 5, paths[::-1])):
        got = {name: (f.phase, f.observation) for name, f in observed(status, code, asked).items()}
        if got != {"long_ids": ("case", None)}:
            raise RuntimeError(f"long id stub: {what} gave {got}")


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GMAIL_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.ROOT / "tests/gmail_read/driver"), "-vet", "-o:none",
                    f"-out:{out}", *define], cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    evidence.self_test()
    long_ids_stub()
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
