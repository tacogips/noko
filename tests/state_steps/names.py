#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:state-steps. It fails when the table does not hold COUNT rows, so a test
cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "flowrun": [
        "records_steps_repeat_only_when_marked",
    ],
    "runhost": [
        "strip_state_accepts_one_directory",
        "state_options_fit_with_every_other_option",
        "state_fingerprint_covers_directory_and_allowances",
        "state_request_id_ignores_the_attempt",
        "http_typed_entry_refuses_a_state_grant",
        "records_failures_hold_no_input",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
