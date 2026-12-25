#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:workflow-calls. It fails when the table does not hold COUNT rows, so a
test cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "flowcore": [
        "call_objects_bind_by_name",
        "call_object_refusals_name_their_rule",
    ],
    "runhost": [
        "the_workflows_pair_is_removed_once_and_whole",
        "other_run_modes_refuse_calls",
        "a_child_gets_only_the_grants_it_needs",
        "the_child_deadline_is_not_before_the_parents",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
