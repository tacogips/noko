"""Mutation controls for the Topics screen: each seeded defect makes exactly its
named tests fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
# Before this folder, so that "mutants" and "check" are the app shell's.
sys.path.insert(0, str(ROOT / "tests/app_shell"))

from check import equal, require  # noqa: E402
from mutants import failed_tests  # noqa: E402

DEFINE = "TOPICS_SCREEN_MUTANT"
PACKAGE = "appscreens/topics"
# value, the tests that must fail
MUTANTS = [
    ("board_always", ["parts_read_on_change"]),
    ("header_count", ["lines_match_filter", "lines_values"]),
    ("lost_is_working", ["lost_agent", "native_store"]),
    ("any_key", ["act_resolves"]),
    ("rescan", ["visible_only"]),
    ("prefix_scan", ["work_follows_view"]),
]


def clean(directory, when):
    failed = failed_tests(directory, f"{when}-clean", PACKAGE, None)
    require(not failed, f"clean run of {PACKAGE} failed: {failed}")


def mutant(directory, entry):
    value, expected = entry
    failed = failed_tests(directory, value, PACKAGE, f"-define:{DEFINE}={value}")
    equal(failed, sorted(expected), f"mutant {value}")
    print(f"mutant {value} failed {', '.join(expected)} only", flush=True)


def main():
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    clean(directory, "before")
    with ThreadPoolExecutor(3) as pool:
        list(pool.map(lambda entry: mutant(directory, entry), MUTANTS))
    clean(directory, "after")


if __name__ == "__main__":
    main()
