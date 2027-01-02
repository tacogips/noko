#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:step-combinations. It fails when the table does not hold COUNT rows, so a
test cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "runhost": [
        "every_kind_names_its_authority",
        "one_switch_decides_who_may_start",
        "base_seals_are_unchanged",
        "allowance_kinds_are_pinned",
        "combined_options_fit_the_buffers",
        "request_given_counts_every_mode",
        "only_a_plain_request_matches_a_seal",
        "resume_gate_decides_continue_and_waits",
        "a_child_owns_its_endpoint",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
