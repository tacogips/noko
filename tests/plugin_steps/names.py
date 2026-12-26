#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:plugin-steps. It fails when the table does not hold COUNT rows, so a test
cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "flowrun": [
        "a_plugin_job_has_the_declared_repeat_and_both_limits",
    ],
    "runhost": [
        "plugin_flags_leave_a_grant_for_the_next_parser",
        "the_plugin_fingerprint_covers_base_directory_and_targets",
        "plugin_requests_refuse_other_run_modes",
        "the_longest_plugin_failure_fits",
        "a_plugin_start_needs_its_grant",
        "a_resume_keeps_the_targets_it_approved",
        "a_refused_plugin_setup_leaves_no_owner",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
