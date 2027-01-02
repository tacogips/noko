"""Mutation controls for the Workflows screen: each seeded defect makes exactly
its named tests fail; a clean run comes before and after.

usage: mutants.py <dir> <binaries of the mode the mutants are built in>
"""
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import fault_controls  # noqa: E402

sys.path.append(str(Path(__file__).resolve().parents[1] / "app_shell"))
import harness  # noqa: E402

CANVAS = "appscreens/flows/canvas"
SCREEN = "appscreens/flows"

# define, value, package, the tests that must fail
MUTANTS = [
    ("FLOWCANVAS_MUTANT", "first_layer", CANVAS, ["longest_path", "layers_match_scan", "loops_go_back"]),
    ("FLOWCANVAS_MUTANT", "frame_free", CANVAS, ["map_frame_values"]),
    ("FLOWS_SCREEN_MUTANT", "reread", SCREEN,
     ["first_read_in_parts", "unchanged_costs_nothing", "stamp_reads_one_part", "failure_keeps_rows",
      "graph_refused", "activation_follows_catalog", "catalog_close_is_held", "one_show_at_a_time",
      "probe_errors_keep_rows"]),
    ("FLOWS_SCREEN_MUTANT", "blind_install", SCREEN, ["install_checks_offer"]),
    ("FLOWS_SCREEN_MUTANT", "source_blind", SCREEN, ["install_names_the_listed_source"]),
    ("FLOWS_SCREEN_MUTANT", "lost_recovery", SCREEN, ["install_reply_publication"]),
    ("FLOWS_SCREEN_MUTANT", "lost_partial", SCREEN, ["install_reply_publication"]),
    ("FLOWS_SCREEN_MUTANT", "lost_priority", SCREEN, ["install_reply_publication"]),
    ("FLOWS_SCREEN_MUTANT", "prefix_scan", SCREEN, ["cost_is_visible_rows"]),
]


def main():
    directory, binaries = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
    if not fault_controls.wanted("verify:app-workflows", [
            row for switch, value in dict.fromkeys([*((switch, value) for switch, value, _, _ in MUTANTS)])
            for row in fault_controls.defines(switch, (value,), "odin")
        ]):
        return
    directory.mkdir(parents=True, mode=0o700)
    packages = [m[2] for m in MUTANTS]
    harness.clean(binaries, directory, "before", packages)
    harness.each(lambda entry: harness.mutant(directory, *entry), MUTANTS)
    harness.clean(binaries, directory, "after", packages)


if __name__ == "__main__":
    main()
