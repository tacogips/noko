#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:data-steps. It fails when the table does not hold COUNT rows, so a test
cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "flowrun": [
        "kind_traits_keep_the_agent_and_command_rules",
        "a_data_job_keeps_its_larger_result_only_outside_a_wave",
        "the_pool_starts_every_recorded_kind_but_agent",
        "job_clock_is_the_pool_clock",
    ],
    "runstore": [
        "a_data_result_replays_at_its_limit_and_not_above",
        "a_worker_result_keeps_the_small_limit",
    ],
    "runhost": [
        "a_cancelled_sleep_never_succeeds",
        "versioned_runs_refuse_other_run_modes",
        "http_typed_entry_refuses_a_data_step",
        "the_join_source_is_the_latest_success_of_the_fanout_step",
        "a_dynamic_gather_slot_is_reused_across_a_compose",
        "step_failures_hold_no_input",
        "a_step_fixture_is_whole_or_absent",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
