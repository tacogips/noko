#+test
package specialist

import "core:strings"
import "core:testing"

@(test)
state_names_round_trip :: proc(t: ^testing.T) {
	for name, state in STATE_NAMES {
		parsed, ok := parse_state(name)
		testing.expect(t, ok)
		testing.expect_value(t, parsed, state)
		testing.expect_value(t, state_name(state), name)
	}
	_, ok := parse_state("Queued")
	testing.expect(t, !ok)
}

@(test)
cancel_admits_only_active_states :: proc(t: ^testing.T) {
	for state in Task_State {
		want := state == .Queued || state == .Running || state == .Needs_Clarification
		testing.expect_value(t, cancel_admit(state), want)
	}
}

@(test)
counters_never_wrap :: proc(t: ^testing.T) {
	value, ok := next_version(0)
	testing.expect(t, ok && value == 1)
	_, at_limit := next_version(max(i64))
	testing.expect(t, !at_limit)
	_, negative := next_version(-1)
	testing.expect(t, !negative)
}

@(test)
reconcile_receipt_wins_over_task_facts :: proc(t: ^testing.T) {
	testing.expect_value(t, reconcile_decide({has_receipt = true, receipt_matches = true}), Reconcile_Decision.Replay)
	testing.expect_value(t, reconcile_decide({has_receipt = true, linked = true, version_matches = true, recovery_required = true}), Reconcile_Decision.Conflict)
	testing.expect_value(t, reconcile_decide({}), Reconcile_Decision.Missing)
	testing.expect_value(t, reconcile_decide({linked = true}), Reconcile_Decision.Version_Conflict)
	testing.expect_value(t, reconcile_decide({linked = true, version_matches = true}), Reconcile_Decision.Invalid_State)
	testing.expect_value(t, reconcile_decide({linked = true, version_matches = true, recovery_required = true}), Reconcile_Decision.Apply)
}

@(test)
delivery_needs_every_fact :: proc(t: ^testing.T) {
	testing.expect(t, delivery_admit(true, true, true))
	testing.expect(t, !delivery_admit(false, true, true))
	testing.expect(t, !delivery_admit(true, false, true))
	testing.expect(t, !delivery_admit(true, true, false))
}

@(test)
evidence_keeps_two_thousand_characters :: proc(t: ^testing.T) {
	long := strings.repeat("é", EVIDENCE_CHARS + 1)
	defer delete(long)
	testing.expect_value(t, len(evidence_prefix(long)), 2 * EVIDENCE_CHARS)
	testing.expect_value(t, evidence_prefix("short"), "short")
	testing.expect(t, !evidence_admit(" \t\n"))
}

@(test)
launch_phases_advance_exactly_one_step :: proc(t: ^testing.T) {
	for current in Launch_Phase {
		for next in Launch_Phase {
			want := int(next) == int(current) + 1
			testing.expect_value(t, launch_phase_next(current, next), want)
		}
	}
	for name, state in DISPATCH_STATE_NAMES {
		parsed, ok := parse_dispatch_state(name)
		testing.expect(t, ok && parsed == state)
		testing.expect_value(t, dispatch_state_name(state), name)
	}
}

@(test)
dispatch_claim_refuses_started_and_foreign_work :: proc(t: ^testing.T) {
	fresh := Dispatch_Claim_Facts{task_state = .Queued}
	testing.expect(t, dispatch_claim_admit(fresh))
	for state in Task_State {
		facts := fresh
		facts.task_state = state
		testing.expect_value(t, dispatch_claim_admit(facts), state == .Queued)
	}
	foreign_owned := fresh
	foreign_owned.has_owner = true
	testing.expect(t, !dispatch_claim_admit(foreign_owned))
	reserved := Dispatch_Claim_Facts {
		task_state = .Queued, has_dispatch = true, dispatch_state = .Prepared,
		dispatch_task_matches = true, child_matches = true,
	}
	testing.expect(t, dispatch_claim_admit(reserved))
	for state in Dispatch_State {
		facts := reserved
		facts.dispatch_state = state
		testing.expect_value(t, dispatch_claim_admit(facts), state == .Prepared)
	}
	other := reserved
	other.child_matches = false
	testing.expect(t, !dispatch_claim_admit(other))
	other = reserved
	other.dispatch_task_matches = false
	testing.expect(t, !dispatch_claim_admit(other))
}

@(test)
finish_needs_the_exact_running_attempt :: proc(t: ^testing.T) {
	testing.expect(t, finish_admit(.Running, true, true, true))
	testing.expect(t, !finish_admit(.Cancel_Requested, true, true, true))
	testing.expect(t, !finish_admit(.Running, false, true, true))
	testing.expect(t, !finish_admit(.Running, true, false, true))
	testing.expect(t, !finish_admit(.Running, true, true, false))
}

@(test)
lease_is_exclusive_until_it_expires :: proc(t: ^testing.T) {
	first, first_ok := lease_acquire_admit(false, false, 0)
	testing.expect(t, first_ok && first == 1)
	_, held := lease_acquire_admit(true, false, 1)
	testing.expect(t, !held)
	taken, taken_ok := lease_acquire_admit(true, true, 1)
	testing.expect(t, taken_ok && taken == 2)
	_, wrapped := lease_acquire_admit(false, false, max(i64))
	testing.expect(t, !wrapped)
	testing.expect(t, lease_hold_admit(true, true))
	testing.expect(t, !lease_hold_admit(false, true))
	testing.expect(t, !lease_hold_admit(true, false))
}
