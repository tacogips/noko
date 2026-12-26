#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:git-steps. It fails when the table does not hold COUNT rows, so a test
cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "flowrun": ["git_traits_and_limit"],
    "runhost": [
        "git_options_parse",
        "git_fingerprint_covers_every_field",
        "old_fingerprints_are_unchanged",
        "git_grant_codes",
        "git_refuses_other_run_modes",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
