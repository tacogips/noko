"""Frozen Watch export and consumer inventory for the reviewed source roster."""

from proof_dispatch import Producer, TraceSet


SEED = 12345
SAMPLES = 80
STEPS = 24
TRACE_COUNT = 80
TRACE_ROWS = 25  # Init followed by 24 transitions.
MAX_TRACE_BYTES = 64 * 1024 * 1024  # Includes the 254-item directed drain.
VARIABLES = ("inp", "s")
PREFIX = "tests/watchproof/prefix.qnt"
SQLITE = "vendor/hako/lib/libhako_sqlite.a"
MUTATIONS_SHA256 = "31f90fe878b8efeafde36ef1ff9cb23567951983b9d93ea5758bdd23c33be38d"

# Counts include init. Expand the source's composed actions and each .then;
# .expect observes the current row. Drain rows are 8 + 4*(count-1) + 4.
# The 65/32 original names are the leading blocks, in declaration order.
# Their archived inputs are a separate obligation from these exports.
DELIVERY = (
    ("Epoch_run", 21),
    ("Epoch_ingress_run", 28),
    ("Epoch_collection_gap_run", 21),
    ("Epoch_dispatch_rights_run", 14),
    ("Epoch_dispatch_refusal_projection_run", 10),
    ("Answer_run", 24),
    ("Answer_result_first_run", 24),
    ("Uncertain_run", 21),
    ("Uncertain_timeout_after_take_run", 20),
    ("Uncertain_timeout_before_take_run", 18),
    ("Uncertain_delivered_before_grace_run", 20),
    ("Uncertain_delivered_grace_run", 20),
    ("Uncertain_delivered_after_grace_run", 20),
    ("Uncertain_pending_tick_run", 17),
    ("Select_run", 20),
    ("Select_predecessor_run", 20),
    ("Select_before_append_run", 17),
    ("Select_orphan_run", 16),
    ("Replace_run", 17),
    ("Replace_dispatch_crash_run", 19),
    ("Replace_uncharged_delta_run", 16),
    ("Replace_ordinary_mapping_run", 16),
    ("Freeze_run", 17),
    ("Freeze_after_debit_run", 17),
    ("Freeze_before_selection_run", 16),
    ("Freeze_expiry_run", 15),
    ("Freeze_replace_expiry_run", 16),
    ("Freeze_suffix_wrong_route_run", 16),
    ("Replace_missing_exit_run", 16),
    ("Replace_missing_join_run", 16),
    ("Replace_missing_retire_run", 16),
    ("Replace_missing_effects_run", 16),
    ("Replace_missing_spent_run", 16),
    ("Replace_missing_started_run", 16),
    ("Replace_missing_ring_run", 16),
    ("Replace_missing_evidence_run", 16),
    ("Replace_missing_receipt_run", 16),
    ("Replace_missing_token_run", 16),
    ("Replace_missing_route_run", 16),
    ("Replace_missing_owner_run", 16),
    ("Replace_missing_grant_run", 16),
    ("Replace_missing_epoch_run", 16),
    ("Replace_missing_job_stop_run", 16),
    ("Replace_missing_fence_run", 16),
    ("Clock_regression_run", 15),
    ("Clock_lost_run", 15),
    ("Clock_cancel_expiry_run", 15),
    ("Clock_heartbeat_run", 15),
    ("Clock_delivery_clipped_run", 15),
    ("Clock_delivery_unclipped_run", 15),
    ("Clock_check_before_run", 15),
    ("Clock_check_equal_run", 15),
    ("Clock_check_after_run", 15),
    ("Clock_stall_before_run", 15),
    ("Clock_stall_equal_run", 15),
    ("Clock_stall_after_run", 15),
    ("Clock_step_before_run", 15),
    ("Clock_step_equal_run", 16),
    ("Clock_step_after_run", 16),
    ("Clock_run_before_run", 15),
    ("Clock_run_equal_run", 15),
    ("Clock_run_after_run", 15),
    ("Clock_absent_session_run", 14),
    ("Clock_claim_before_run", 17),
    ("Clock_claim_equal_run", 18),
    # Additions in the amended model.
    ("Clock_claim_after_run", 18),
    ("Freeze_reserved_sibling_run", 11),
    ("Freeze_unconsumed_sibling_run", 12),
    ("Freeze_consumed_sibling_run", 13),
    ("Freeze_started_sibling_run", 14),
    ("Freeze_completed_sibling_run", 15),
    ("Epoch_heartbeat_request_run", 24),
    ("Answer_callback_before_collection_run", 21),
    ("Answer_output_beyond_watermark_run", 24),
    ("Uncertain_engine_latch_run", 21),
    ("Clock_timeout_revokes_first_run", 18),
    ("Clock_take_at_deadline_run", 18),
    ("Clock_take_after_deadline_run", 18),
    ("Clock_take_before_timeout_run", 18),
    ("Clock_regressed_receipt_run", 23),
    ("Clock_monotone_receipt_run", 22),
    ("Clock_regressed_reserve_run", 11),
    ("Clock_monotone_reserve_run", 11),
    ("Select_read_reset_run", 23),
    ("Select_predecessor_recovery_run", 20),
    ("Select_predecessor_cancel_run", 16),
    ("Select_acknowledged_owner_run", 17),
    ("Select_acknowledged_visitor_run", 17),
    ("Replace_immediate_claim_start_run", 19),
    ("Replace_rotated_claim_start_run", 20),
    ("Replace_successor_stale_rights_run", 23),
    ("Replace_unconsumed_successor_run", 19),
    ("Replace_denied_join_completion_run", 17),
    ("Replace_denied_join_cut_run", 17),
    ("Replace_expiry_completion_run", 17),
    ("Replace_expiry_metadata_cut_run", 17),
    ("Replace_cancel_before_pair_run", 16),
    ("Replace_root_expiry_before_pair_run", 16),
    ("Replace_pair_tamper_run", 21),
    ("Freeze_suffix_boundaries_run", 22),
    ("Freeze_suffix_absent_cost_run", 16),
    ("Freeze_suffix_missing_start_run", 10),
    ("Freeze_suffix_unknown_delivery_run", 23),
    ("Freeze_suffix_lost_evidence_run", 22),
)

REFILL = (
    ("Partial_run", 18),
    ("Partial_join_once_run", 19),
    ("Partial_short_run", 15),
    ("Partial_width_one_run", 11),
    ("Partial_full_group_short_run", 15),
    ("Partial_full_group_exact_run", 18),
    ("Partial_full_group_surplus_run", 17),
    ("Last_run", 15),
    ("Last_issue_first_run", 15),
    ("Last_inside_group_run", 11),
    ("Last_inside_group_spent_run", 11),
    ("Last_rerun_first_run", 18),
    ("Last_handover_first_run", 18),
    ("Join_run", 17),
    ("Join_source_short_run", 3),
    ("Join_exact_run", 14),
    ("Join_surplus_run", 17),
    ("Join_empty_run", 6),
    ("Join_width_one_run", 14),
    ("Join_cancel_refill_run", 10),
    ("Join_cancel_held_sibling_run", 13),
    ("Pair_run", 16),
    ("Pair_reserved_join_recovery_run", 17),
    ("Pair_reverse_run", 16),
    ("Pair_usage_duplicates_run", 18),
    ("Pair_mismatched_delta_run", 18),
    ("Pair_old_key_run", 16),
    ("Pair_retired_overflow_run", 13),
    ("Pair_unknown_pending_run", 12),
    ("Pair_duplicate_suffix_run", 16),
    ("Pair_engine_overflow_run", 16),
    ("Pair_aggregate_overflow_run", 16),
    # Additions in the amended model.
    ("Refill_full_regression_run", 14),
    ("Refill_full_monotone_run", 14),
    ("Refill_full_frozen_tail_run", 17),
    ("Refill_room_regression_run", 15),
    ("Refill_room_monotone_run", 15),
    ("Refill_width_one_regression_run", 10),
    ("Refill_width_one_monotone_run", 10),
    ("Refill_receipt_regression_run", 15),
    ("Refill_receipt_monotone_run", 15),
    ("Refill_stall_regression_run", 14),
    ("Refill_stall_monotone_run", 18),
    ("Refill_overflow_regression_run", 13),
    ("Refill_overflow_monotone_run", 13),
    ("Refill_redispatch_regression_run", 15),
    ("Refill_redispatch_without_overflow_run", 15),
    ("Refill_redispatch_monotone_run", 17),
    ("Refill_cancel_clock_loss_run", 14),
    ("Refill_clock_loss_run", 14),
    ("Refill_root_equality_run", 15),
    ("Refill_engine_clock_refusal_run", 15),
    ("Refill_cap_rerun_closure_run", 18),
    ("Refill_cap_handover_closure_run", 18),
    ("Refill_single_window_join_run", 11),
    ("Refill_static_maximum_drain_run", 40),
    ("Refill_window_maximum_drain_run", 1024),
)

# Source histories with a Take before the first Nudge_Result, the explicit
# retirement boundary of the take-only consumer. Keep even the predicted red
# deadline paths. Clock_timeout_revokes_first_run belongs to full Delivery.
DIRECTED_TAKE = (
    "Answer_run",
    "Answer_result_first_run",
    "Uncertain_run",
    "Uncertain_timeout_after_take_run",
    "Uncertain_delivered_before_grace_run",
    "Uncertain_delivered_grace_run",
    "Uncertain_delivered_after_grace_run",
    "Clock_claim_before_run",
    "Clock_claim_equal_run",
    "Clock_claim_after_run",
    "Answer_callback_before_collection_run",
    "Answer_output_beyond_watermark_run",
    "Uncertain_engine_latch_run",
    "Clock_take_at_deadline_run",
    "Clock_take_after_deadline_run",
    "Clock_take_before_timeout_run",
    "Clock_regressed_receipt_run",
    "Clock_monotone_receipt_run",
    "Freeze_suffix_unknown_delivery_run",
)

ORIGINAL_TESTS = (
    "runhost.watchproof_window_join_uses_selected_nudge_room",
    "runhost.watchproof_answer_requires_one_definite_transport_receipt",
    "runhost.watchproof_replace_rejects_unjoined_and_uncharged",
    "runhost.watchproof_boundary_vectors",
    "runhost.watchproof_frozen_suffix",
    "runhost.watchproof_refill_rejects_sibling_attachment",
    "runhost.watchproof_refill_recovery_freezes_dispatched",
    "runhost.watchproof_refill_regressed_reserve_freezes",
    "runhost.watchproof_delivery_collection_gap",
    "runhost.watchproof_delivery_durable_prefixes",
    "runhost.watchproof_delivery_mail_deadlines",
    "runhost.watchproof_delivery_denied_stop_freezes",
    "runhost.watchproof_delivery_joined_authority",
    "runhost.watchproof_delivery_selection_expiry",
    "runhost.watchproof_delivery_joined_suffix",
    "runhost.watchproof_refill_maximum_static_drain",
    "runhost.watchproof_refill_maximum_window_drain",
)
ADDED_TESTS = (
    "runhost.watchproof_delivery_uncapped_dispatch",
    "runhost.watchproof_delivery_malformed_negotiation",
    "runhost.watchproof_delivery_physical_grant_refusals",
    "runhost.watchproof_delivery_worker_deadline_precedes_exec",
)

# Compare with the pinned mutation helper. These are first differences,
# not observed failures. Source edits and verdicts belong to isolated runs.
MUTATION_CONSUMERS = (
    ("epoch-generation", "Epoch_ingress_run.itf.json",
     "Output status expected Stale_Generation got Progress"),
    ("epoch-heartbeat", "runhost.watchproof_window_join_uses_selected_nudge_room",
     "Epoch timer last_progress_ms"),
    ("answer-take", "runhost.watchproof_answer_requires_one_definite_transport_receipt",
     "Answer command take"),
    ("replace-join", "runhost.watchproof_replace_rejects_unjoined_and_uncharged",
     "Replace confirmation joined"),
    ("replace-debit", "runhost.watchproof_replace_rejects_unjoined_and_uncharged",
     "Replace selected R"),
    ("join-nudge-room", "runhost.watchproof_window_join_uses_selected_nudge_room",
     "Join claim selected cause, issued and joined"),
    ("pair-double-retire", "runhost.watchproof_window_join_uses_selected_nudge_room",
     "Pair closure units"),
    ("replace-unbilled-row", "runhost.watchproof_replace_rejects_unjoined_and_uncharged",
     "Replace fold charge-stripped delta"),
)

REFUTATIONS = (
    ("delivery", ("neverEpoch", "neverAnswer", "neverUncertain",
                  "neverSelect", "neverReplace", "neverFreeze")),
    ("refill", ("neverPartial", "neverLast", "neverJoin", "neverPair")),
)


def producers() -> tuple[Producer, ...]:
    entries = [
        Producer("prefix-check", ("raven", "quint", "check", PREFIX)),
        Producer("budget-safe", ("raven", "quint", "verify", "tests/attempt_watch/budget.qnt",
                                 "--invariant", "safe")),
        Producer("refill-lean", ("raven", "lean", "prove", "tests/watchproof/Refill.lean")),
    ]
    for (stem, predicates), cases in zip(REFUTATIONS, (DELIVERY, REFILL), strict=True):
        path = f"tests/watchproof/{stem}.qnt"
        entries.extend((
            Producer(f"{stem}-check", ("raven", "quint", "check", path)),
            Producer(f"{stem}-named",
                     ("quint", "test", path, "--backend", "rust", "--match", "_run$",
                      "--seed", str(SEED), "--out-itf", "{output}/{test}.itf.json"),
                     TraceSet(VARIABLES, cases, SEED, MAX_TRACE_BYTES)),
            Producer(f"{stem}-sim",
                     ("quint", "run", path, "--backend", "rust", "--invariant", "safe",
                      "--max-samples", str(SAMPLES), "--n-traces", str(TRACE_COUNT),
                      "--max-steps", str(STEPS), "--seed", str(SEED),
                      "--out-itf", "{output}/{seq}.itf.json"),
                     TraceSet(VARIABLES, ((None, TRACE_ROWS),) * TRACE_COUNT, SEED, MAX_TRACE_BYTES)),
            Producer(f"{stem}-safe", ("raven", "quint", "verify", path, "--invariant", "safe")),
        ))
        entries.extend(
            Producer(f"{stem}-{name}", ("raven", "quint", "refute", path, name,
                                        "--seed", "42", "--sim-samples", "20000", "--sim-steps", "60"))
            for name in predicates
        )
    return tuple(entries)
