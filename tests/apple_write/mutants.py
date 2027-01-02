"""Mutation controls for the changes of `noko apple`: each seeded defect builds
and makes exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir> [<clean driver>]
"""
from pathlib import Path
import sys

import check

# The run is that of tests/apple_read, as are the driver and the fake Mac.
sys.path.append(str(Path(__file__).resolve().parents[1] / "apple_read"))
import mutation  # noqa: E402

MUTANTS = {
    "unknown_as_clean": "outcome",
    "first_occurrence": "series",
    "attachments_dropped": "attachments",
    "clock_tab_ignored": "clock_tab",
    "raw_input": "injection",
}
# Every case that runs the driver; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "shipped"]


def main():
    mutation.self_test()
    mutation.controls(
        sys.argv[1:], MUTANTS,
        lambda directory, name: mutation.build_driver(directory, name, check.ROOT / "tests" / "apple_read" / "driver",
                                                      check.ROOT, check.PROCESS_LIMIT),
        lambda driver, directory: check.run_cases(driver, driver, directory, CASES))


if __name__ == "__main__":
    main()
