"""Mutation controls for Gmail drafts and sending: each seeded defect builds and
makes exactly its named cases fail; a clean run comes before and after.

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
    "flag_ignored": {"needs_the_flag": "needs_the_flag/send-message/sent"},
    "wide_scope": {
        "needs_the_send_scope": "needs_the_send_scope/modify-only/sent",
        "send_scope_swapped_in_lock_wait": "send_scope_swapped_in_lock_wait/expired-replacement/refreshed",
    },
    "repeat_unknown": {"lost_answer": "lost_answer/send/repeated"},
    "update_sends": {
        "draft_change": "draft_change/update/target",
        "drafts_never_send": "drafts_never_send/update/sent",
        "upload": "upload/sending-session/piece-sent",
    },
    "loss_forgotten": {"upload_lost": "upload_lost/lost-piece/forgotten"},
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_cli"]


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:GMAIL_WRITE_MUTANT={name}"] if name else []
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
