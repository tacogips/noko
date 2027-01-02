#+test
package hookintake_policy

import "core:testing"

base_facts :: proc() -> Admit_Facts {
	return {key_quota = 4, outcome_quota = 4, next_position = 1, kind_supported = true}
}

@(test)
freshness_endpoints_and_extremes :: proc(t: ^testing.T) {
	testing.expect_value(t, fresh_decide(1000, 700, 300, true), Fresh_Verdict.Fresh)
	testing.expect_value(t, fresh_decide(1000, 1300, 300, true), Fresh_Verdict.Fresh)
	testing.expect_value(t, fresh_decide(1000, 699, 300, true), Fresh_Verdict.Stale)
	testing.expect_value(t, fresh_decide(1000, 1301, 300, true), Fresh_Verdict.Stale)
	testing.expect_value(t, fresh_decide(1000, 1000, 0, true), Fresh_Verdict.Fresh)
	testing.expect_value(t, fresh_decide(1000, 1001, 0, true), Fresh_Verdict.Stale)
	testing.expect_value(t, fresh_decide(1000, 1000, 301, true), Fresh_Verdict.Invalid)
	testing.expect_value(t, fresh_decide(1000, 1000, -1, true), Fresh_Verdict.Invalid)
	testing.expect_value(t, fresh_decide(1000, 1000, 300, false), Fresh_Verdict.Invalid)
	testing.expect_value(t, fresh_decide(min(i64), max(i64), 300, true), Fresh_Verdict.Stale)
	testing.expect_value(t, fresh_decide(max(i64), 0, 300, true), Fresh_Verdict.Stale)
}

@(test)
profile_id_rules :: proc(t: ^testing.T) {
	testing.expect_value(t, header_decide(.Svix_V1, true, true), Header_Verdict.Ok)
	testing.expect_value(t, header_decide(.Svix_V1, false, false), Header_Verdict.Missing_Id)
	testing.expect_value(t, header_decide(.Svix_V1, true, false), Header_Verdict.Bad_Id)
	testing.expect_value(t, header_decide(.Timestamp_Body_V1, false, false), Header_Verdict.Ok)
	testing.expect_value(t, header_decide(.Timestamp_Body_V1, true, true), Header_Verdict.Forbidden_Id)
}

@(test)
gate_orders_authority_before_everything :: proc(t: ^testing.T) {
	ok := Request_Facts{authenticated = true, instance_ok = true, source_ok = true, scope_ok = true, fresh = true}
	testing.expect_value(t, gate_decide(ok), Gate_Verdict.Proceed)
	bad := ok
	bad.authenticated = false
	bad.scope_ok = false
	testing.expect_value(t, gate_decide(bad), Gate_Verdict.Unauthorized)
	bad = ok
	bad.scope_ok = false
	testing.expect_value(t, gate_decide(bad), Gate_Verdict.Forbidden)
	bad = ok
	bad.source_ok = false
	testing.expect_value(t, gate_decide(bad), Gate_Verdict.Forbidden)
	bad = ok
	bad.instance_ok = false
	testing.expect_value(t, gate_decide(bad), Gate_Verdict.Forbidden)
	bad = ok
	bad.fresh = false
	bad.fetched = true
	testing.expect_value(t, gate_decide(bad), Gate_Verdict.Stale)
	bad = ok
	bad.cancelled = true
	bad.fetched = true
	testing.expect_value(t, gate_decide(bad), Gate_Verdict.Cancel)
	bad = ok
	bad.fetched = true
	testing.expect_value(t, gate_decide(bad), Gate_Verdict.Drop_Fetched)
}

@(test)
new_event_is_accepted_with_one_pending_row :: proc(t: ^testing.T) {
	v := admit_decide(base_facts())
	testing.expect_value(t, v, Admit_Verdict.Accept)
	e := admit_effects(v)
	testing.expect_value(t, e, Effects{new_keys = 1, new_outcomes = 1, new_pending = 1})
	testing.expect_value(t, admit_status(v), Status.Accepted)
}

@(test)
replay_key_is_checked_first_and_conflicts_on_change :: proc(t: ^testing.T) {
	f := base_facts()
	f.replay_found = true
	f.replay_same = true
	f.relay_found = true
	f.keys = 4
	f.outcomes = 4
	f.unsettled = true
	f.cancelled = true
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Duplicate)
	testing.expect_value(t, admit_status(.Duplicate), Status.Duplicate)
	f.replay_same = false
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Conflict)
	f.replay_same = true
	f.replay_dead = true
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Duplicate_Dead)
	testing.expect_value(t, admit_status(.Duplicate_Dead), Status.Dead_Lettered)
}

@(test)
equivalent_content_binds_one_alias_and_no_new_outcome :: proc(t: ^testing.T) {
	f := base_facts()
	f.relay_found = true
	f.relay_same = true
	f.keys = 1
	f.outcomes = 1
	v := admit_decide(f)
	testing.expect_value(t, v, Admit_Verdict.Alias)
	testing.expect_value(t, admit_effects(v), Effects{new_keys = 1})
	f.relay_dead = true
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Alias_Dead)
	f.relay_same = false
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Conflict)
	f.relay_same = true
	f.keys = 4
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Pressure)
}

@(test)
capacity_and_unsettled_refuse_new_allocations :: proc(t: ^testing.T) {
	f := base_facts()
	f.keys = 4
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Pressure)
	f = base_facts()
	f.outcomes = 4
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Pressure)
	f = base_facts()
	f.unsettled = true
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Pressure)
	testing.expect_value(t, admit_status(.Pressure), Status.Pressure)
	f = base_facts()
	f.next_position = 5
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Exhausted)
	f = base_facts()
	f.cursor = max(i64)
	f.next_position = max(i64)
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Exhausted)
	f = base_facts()
	f.intake_seq = max(i64)
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Exhausted)
}

@(test)
unsupported_kind_is_a_dead_letter_without_a_position :: proc(t: ^testing.T) {
	f := base_facts()
	f.kind_supported = false
	f.next_position = 99
	f.unsettled = true
	v := admit_decide(f)
	testing.expect_value(t, v, Admit_Verdict.Dead_Letter)
	e := admit_effects(v)
	testing.expect_value(t, e.new_pending, 0)
	testing.expect_value(t, e.new_dead, 1)
	testing.expect_value(t, e.cursor_moves, 0)
	testing.expect_value(t, admit_status(v), Status.Dead_Lettered)
}

@(test)
cancellation_blocks_new_effects_only :: proc(t: ^testing.T) {
	f := base_facts()
	f.cancelled = true
	v := admit_decide(f)
	testing.expect_value(t, v, Admit_Verdict.Cancel)
	testing.expect_value(t, admit_effects(v), Effects{})
	f.relay_found = true
	f.relay_same = true
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Cancel)
}

@(test)
invalid_facts_and_zero_quotas_are_refused :: proc(t: ^testing.T) {
	f := base_facts()
	f.key_quota = 0
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Invalid)
	f = base_facts()
	f.cursor = -1
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Invalid)
	f = base_facts()
	f.keys = -1
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Invalid)
}

@(test)
no_verdict_moves_the_delivery_cursor :: proc(t: ^testing.T) {
	for v in Admit_Verdict {
		testing.expect_value(t, admit_effects(v).cursor_moves, 0)
	}
	for v in Admit_Verdict {
		e := admit_effects(v)
		testing.expect(t, e.new_pending + e.new_dead <= 1)
	}
}

@(test)
every_verdict_has_a_fixed_effect_and_status :: proc(t: ^testing.T) {
	Row :: struct {
		v:  Admit_Verdict,
		e:  Effects,
		st: Status,
	}
	rows := [?]Row {
		{.Accept, {new_keys = 1, new_outcomes = 1, new_pending = 1}, .Accepted},
		{.Dead_Letter, {new_keys = 1, new_outcomes = 1, new_dead = 1}, .Dead_Lettered},
		{.Duplicate, {}, .Duplicate},
		{.Duplicate_Dead, {}, .Dead_Lettered},
		{.Alias, {new_keys = 1}, .Duplicate},
		{.Alias_Dead, {new_keys = 1}, .Dead_Lettered},
		{.Conflict, {}, .Conflict},
		{.Pressure, {}, .Pressure},
		{.Exhausted, {}, .Unavailable},
		{.Cancel, {}, .Unavailable},
		{.Invalid, {}, .Unavailable},
	}
	testing.expect_value(t, len(rows), len(Admit_Verdict))
	for r in rows {
		testing.expect_value(t, admit_effects(r.v), r.e)
		testing.expect_value(t, admit_status(r.v), r.st)
	}
}

@(test)
alias_respects_cancellation_and_quota_order :: proc(t: ^testing.T) {
	f := base_facts()
	f.relay_found = true
	f.relay_same = true
	f.cancelled = true
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Cancel)
	f.keys = 4
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Pressure)
	f = base_facts()
	f.relay_found = true
	f.relay_same = true
	f.unsettled = true
	f.outcomes = 4
	f.next_position = 99
	testing.expect_value(t, admit_decide(f), Admit_Verdict.Alias)
}

@(test)
checkpoint_relations ::proc(t: ^testing.T) {
	testing.expect_value(t, checkpoint_decide(3, 3, 3), Checkpoint.Equal)
	testing.expect_value(t, checkpoint_decide(0, 0, 0), Checkpoint.Equal)
	testing.expect_value(t, checkpoint_decide(2, 3, 3), Checkpoint.Lagging)
	testing.expect_value(t, checkpoint_decide(0, 3, 3), Checkpoint.Lagging)
	testing.expect_value(t, checkpoint_decide(4, 3, 3), Checkpoint.Ahead)
	testing.expect_value(t, checkpoint_decide(3, 2, 3), Checkpoint.Hole)
}
