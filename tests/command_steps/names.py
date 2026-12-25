#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:command-steps. It fails when the table does not hold COUNT rows, so a
test cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "flowrun": ["a_command_job_reports_each_end_and_copies_its_input"],
    "runstore": [
        "command_header_is_version_four_and_only_the_journal_readers_take_it",
        "versions_are_never_mixed_with_the_command_flag",
        "failure_evidence_needs_the_command_flag_and_one_closure",
        "window_versions_are_distinct_and_bound_into_digests",
    ],
    "runhost": [
        "command_binding_is_the_plan_magic_with_the_version_two_header",
        "no_binding_magic_takes_a_command_journal_header",
        "the_commands_pair_is_removed_once_and_whole",
        "the_fingerprint_seals_the_directory_and_the_agent_grant",
        "http_typed_entry_refuses_a_command_grant",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
