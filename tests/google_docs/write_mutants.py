"""Mutation controls for the changes of `noko gdocs` (noko-gdocs-write.md,
section 9): each seeded defect builds and makes exactly its named case fail; a
clean run comes before and after.

usage: write_mutants.py <dir>
"""
from pathlib import Path
import sys

import mutants
import write_check

MUTANTS = {
    "confirm_ignored": "guards",
    "names_unchecked": "bodies",
    "retry_write": "outcomes",
    "unknown_as_failed": "outcomes",
    "early_done": "upload_refused",
    "stall_more": "upload_refused",
    "last_as_part": "upload_refused",
}


if __name__ == "__main__":
    mutants.control(Path(sys.argv[1]).resolve(), MUTANTS, write_check.CASES)
