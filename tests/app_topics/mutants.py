"""Mutation controls for the Topics screen: each seeded defect makes exactly its
named tests fail; a clean run comes before and after.

usage: mutants.py <dir> <binaries of the mode the mutants are built in>
"""
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

sys.path.append(str(Path(__file__).resolve().parents[1] / "app_shell"))
import harness  # noqa: E402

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


def main():
    directory, binaries = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    if not fault_controls.wanted("verify:app-topics", fault_controls.defines(
            DEFINE, (row[0] for row in MUTANTS), "odin/" + PACKAGE)):
        return
    directory.mkdir(parents=True, mode=0o700)
    harness.clean(binaries, directory, "before", [PACKAGE])
    harness.each(lambda m: harness.mutant(directory, DEFINE, m[0], PACKAGE, m[1]), MUTANTS)
    harness.clean(binaries, directory, "after", [PACKAGE])


if __name__ == "__main__":
    main()
