"""Mutation controls for the changes of `noko gdocs` (noko-gdocs-write.md,
section 9): each seeded defect builds and makes exactly its named case fail; a
clean run comes before and after.

usage: write_mutants.py <dir>
"""
from pathlib import Path
import sys

import mutants
import write_check

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "confirm_ignored": {"guards": "guards/wrong-confirmation/sent"},
    "names_unchecked": {"bodies": "bodies/unknown-name/sent"},
    "retry_write": {"outcomes": "outcomes/POST-503/requests"},
    "unknown_as_failed": {"outcomes": "outcomes/POST-302/code"},
    "early_done": {"upload_refused": "upload_refused/early-2xx/done"},
    "stall_more": {"upload_refused": "upload_refused/fourth-stall/requests"},
    "last_as_part": {"upload_refused": "upload_refused/last-500/code"},
}


if __name__ == "__main__":
    mutants.control(Path(sys.argv[1]).resolve(), MUTANTS, write_check.CASES)
