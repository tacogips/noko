#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:container-steps. It fails when the table does not hold COUNT rows, so a
test cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "flowcore": ["container_row_is_a_declared_repeat"],
    "runhost": [
        "container_flag_is_stripped_exactly",
        "container_fingerprint_binds_every_part",
        "container_requests_exclude_other_modes",
        "container_names_differ_by_ticket_and_binding",
        "container_failures_hold_no_output",
        "the_callee_probes_use_what_the_root_left",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
