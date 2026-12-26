#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:otlp-traces. It fails when the table does not hold COUNT rows, so a
test cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "telemetry": [
        "off_unless_an_address_is_set",
        "capacity_and_service_rules",
        "each_sensitive_word_redacts_in_any_case",
        "the_ring_equals_a_plain_list",
        "steps_begin_and_end_once",
        "the_body_is_exact",
        "a_batch_ends_at_a_whole_span",
    ],
    "telemetry/export": [
        "addresses_become_one_trace_url",
        "only_the_chosen_authority_is_reachable",
        "a_private_address_needs_the_users_choice",
        "losses_are_counted_and_named",
        "the_budget_covers_setup_and_encoding",
    ],
    "runhost": [
        "a_trace_is_opened_by_run_resume_and_continue_only",
        "the_report_decides_the_root_status",
        "committed_records_open_and_close_steps",
    ],
}
PACKAGE_NAMES = {"telemetry": "telemetry", "telemetry/export": "telemetry_export", "runhost": "runhost"}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (PACKAGE_NAMES[package], name) for name in rows))
