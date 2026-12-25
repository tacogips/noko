"""Mutation controls for `noko apple`: each seeded defect builds and makes
exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir> [<clean driver>]
"""
import sys

import check
import mutation

MUTANTS = {
    "denied_as_empty": "calendar_denied",
    "cursor_unbound": "paging",
    "raw_input": "injection",
    "attachment_in_body": "mail_body",
    "deadline_ignored": "deadline",
}
# Every case that runs the driver; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "shipped"]


def main():
    mutation.self_test()
    mutation.controls(
        sys.argv[1:], MUTANTS,
        lambda directory, name: mutation.build_driver(directory, name, check.HERE / "driver", check.ROOT,
                                                      check.PROCESS_LIMIT),
        lambda driver, directory: check.run_cases(driver, driver, directory, CASES))


if __name__ == "__main__":
    main()
