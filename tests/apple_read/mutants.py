"""Mutation controls for `noko apple`: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir> [<clean driver>]
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import traceback

import check
import mutation
import fault_controls  # noqa: E402

MUTANTS = {
    "denied_as_empty": "calendar_denied",
    "cursor_unbound": "paging",
    "raw_input": "injection",
    "attachment_in_body": "mail_body",
    "deadline_ignored": "deadline",
}
# Every case that runs the driver; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "shipped"]


# No process has this number: macOS numbers stay below 100000.
DEAD = 99_999_999


def deadline_controls():
    """Scripted starts, completions and answers through the real deadline case:
    only the finished sleep of the one child it started counts for the mutant.
    The directory is left for the operator to clean up."""
    scratch = Path(tempfile.mkdtemp(prefix="apple-deadline-"))

    def outcome(label, starts=(DEAD,), completed=None, code=6, name="NATIVE_FAILURE", stale=None):
        directory = scratch / label
        directory.mkdir()

        def complete(pid):
            (directory / "slept.json").write_text(json.dumps({"pid": pid}))

        if stale is not None:
            complete(stale)

        class Scripted:
            dir = directory
            made = []

            def records(self):
                return list(self.made)

            def apple(self, *_, **__):
                self.made = [{"pid": pid} for pid in starts]
                if completed is not None:
                    complete(completed)
                said = {"ok": True, "data": []} if name is None else {"ok": False, "code": name, "message": "m"}
                done = subprocess.CompletedProcess([], code, json.dumps(said).encode(), b"")
                return check.Result(done, "")

        try:
            check.deadline(Scripted())
        except AssertionError:
            return traceback.format_exc()
        return None

    def counts(failure):
        return failure is not None and mutation.shows(failure, "deadline_ignored")

    check.require(outcome("clean", name="TIMEOUT") is None, "deadline control: a clean timeout failed")
    check.require(counts(outcome("finished", completed=DEAD)), "deadline control: the finished sleep did not count")
    for label, how in (("no-start", {"starts": ()}),
                       ("start-alone", {}),
                       ("two-starts", {"starts": (DEAD, DEAD), "completed": DEAD}),
                       ("stale", {"stale": DEAD}),
                       ("another-pid", {"completed": DEAD - 1}),
                       ("alive", {"starts": (os.getpid(),), "completed": os.getpid()}),
                       ("timeout-after-finish", {"completed": DEAD, "name": "TIMEOUT"}),
                       ("another-exit", {"completed": DEAD, "code": 5}),
                       ("success", {"completed": DEAD, "code": 0, "name": None})):
        failure = outcome(label, **how)
        check.require(failure is not None and not counts(failure), f"deadline control: {label} passed or counted")


def main():
    mutation.validate_arguments(sys.argv[1:])
    mutation.self_test()
    deadline_controls()
    if fault_controls.wanted("verify:apple-read", fault_controls.defines(
            "APPLE_MUTANT", MUTANTS, "odin/connectors/apple")):
        mutation.controls(
            sys.argv[1:], MUTANTS,
            lambda directory, name: mutation.build_driver(directory, name, check.HERE / "driver", check.ROOT,
                                                          check.PROCESS_LIMIT),
            lambda driver, directory: check.run_cases(driver, driver, directory, CASES))


if __name__ == "__main__":
    main()
