#!/usr/bin/env python3
"""names.py PACKAGE COUNT: the focused tests of one package for
verify:dynamic-fanout. It fails when the table does not hold COUNT rows, so a
test cannot drop out of the gate unnoticed."""
import sys

TABLE = {
    "flowcore": [
        "items_are_read_as_written_by_hand",
        "item_refusals_name_their_rule",
        "decoding_in_place_equals_decoding_apart",
        "a_free_slot_takes_the_next_item",
        "the_whole_wave_must_fit_the_budget",
        "an_empty_wave_readies_the_join",
        "the_old_settle_refuses_a_dynamic_route",
    ],
    "runstore": [
        "header_five_round_trips_and_old_headers_do_not_move",
        "wide_items_need_header_five",
    ],
    "runhost": [
        "the_dynamic_binding_is_the_model_magic_with_the_version_two_header",
        "a_dynamic_binding_never_pairs_as_legacy",
        "gather_items_come_from_the_stored_result",
        "other_run_modes_refuse_dynamic_items",
    ],
}

package, count = sys.argv[1], int(sys.argv[2])
rows = TABLE[package]
if len(rows) != count or len(set(rows)) != count:
    sys.exit("names: %s holds %d tests, expected %d" % (package, len(rows), count))
print(",".join("%s.%s" % (package, name) for name in rows))
