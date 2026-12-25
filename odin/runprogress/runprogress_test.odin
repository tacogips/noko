#+test
package runprogress

import fr "../flowrun"
import rc "../recovery"
import rs "../runstate"
import "core:testing"

@(private)
key_of :: proc(attempt: u64) -> rs.Key {
	return rs.Key{identity = {run_id = 7}, ticket = fr.Ticket{run_id = 7, serial = 1}, attempt = attempt}
}

@(private)
bound_of :: proc() -> Bound {
	return Bound{live = true, dispatched = true, started = true, generation = 3, key = key_of(1), last_seq = 4}
}

@(test)
decimal_is_canonical :: proc(t: ^testing.T) {
	for bad in ([]string{"", "00", "01", "+1", "-1", "1 ", "1a", "0x1", "18446744073709551616"}) {
		_, ok := parse_decimal(bad)
		testing.expectf(t, !ok, "%q is not canonical", bad)
	}
	v, ok := parse_decimal("18446744073709551615")
	testing.expect(t, ok && v == max(u64))
	v, ok = parse_decimal("0")
	testing.expect(t, ok && v == 0)
}

@(test)
policy_resolves_the_documented_pair :: proc(t: ^testing.T) {
	p, st := request_policy_text("5", "1", 300_000)
	testing.expect_value(t, st, Pair_Status.Ok)
	testing.expect(t, p.enabled && p.stall_ms == 5000 && p.check_ms == 5000 && p.max_replacements == 1)
	testing.expect_value(t, p.grace_ms, u64(rc.DEFAULT_GRACE_S * 1000))
	testing.expect_value(t, p.max_nudges, u32(rc.DEFAULT_NUDGES))
	p, st = request_policy_text("180", "0", 300_000)
	testing.expect(t, st == .Ok && p.check_ms == 30_000 && p.max_replacements == 0)
}

@(test)
policy_rejects_invalid_pairs_before_creation :: proc(t: ^testing.T) {
	cases := []struct {s, n: string, deadline: u64, want: Pair_Status}{
		{"0", "1", 300_000, .Bad_Stall},
		{"x", "1", 300_000, .Bad_Stall},
		{"5", "33", 300_000, .Bad_Replacements},
		{"5", "-1", 300_000, .Bad_Replacements},
		{"5", "01", 300_000, .Bad_Replacements},
		{"300", "1", 300_000, .Budget},
		{"18446744073709551615", "1", 300_000, .Policy},
	}
	for c in cases {
		_, st := request_policy_text(c.s, c.n, c.deadline)
		testing.expectf(t, st == c.want, "%s %s got %v want %v", c.s, c.n, st, c.want)
	}
	_, st := request_policy_text("5", "32", 300_000)
	testing.expect_value(t, st, Pair_Status.Ok)
}

@(test)
only_matching_nonempty_output_is_progress :: proc(t: ^testing.T) {
	b := bound_of()
	ev := Evidence{kind = .Output, generation = 3, key = key_of(1), seq = 5, text_len = 2}
	req, a := admit(b, ev, 90)
	testing.expect(t, a == .Progress && req.op == .Progress && req.progress == .Output && req.seq == 5 && req.id == 90)

	hb := ev
	hb.kind = .Heartbeat
	req, a = admit(b, hb, 91)
	testing.expect(t, a == .Liveness && req.op == .Heartbeat, "heartbeat is liveness only")

	for k in ([]Kind{.Snapshot, .Warning, .Usage, .Other}) {
		e := ev
		e.kind = k
		_, a = admit(b, e, 1)
		testing.expectf(t, a == .Ignored, "%v never moves progress", k)
	}
	empty := ev
	empty.text_len = 0
	_, a = admit(b, empty, 1)
	testing.expect_value(t, a, Admit.Ignored)
}

@(test)
stale_and_repeated_evidence_is_rejected :: proc(t: ^testing.T) {
	b := bound_of()
	ev := Evidence{kind = .Output, generation = 3, key = key_of(1), seq = 5, text_len = 1}
	wrong_gen := ev
	wrong_gen.generation = 2
	_, a := admit(b, wrong_gen, 1)
	testing.expect_value(t, a, Admit.Stale_Generation)
	old_key := ev
	old_key.key = key_of(2)
	_, a = admit(b, old_key, 1)
	testing.expect_value(t, a, Admit.Stale_Key)
	for seq in ([]u64{0, 4, 6, 99}) {
		e := ev
		e.seq = seq
		_, a = admit(b, e, 1)
		testing.expectf(t, a == .Bad_Sequence, "seq %d", seq)
	}
	for field in 0 ..< 3 {
		x := b
		switch field {
		case 0: x.live = false
		case 1: x.dispatched = false
		case 2: x.started = false
		}
		_, a = admit(x, ev, 1)
		testing.expect_value(t, a, Admit.Inactive)
	}
	wrap := b
	wrap.last_seq = max(u64)
	_, a = admit(wrap, ev, 1)
	testing.expect_value(t, a, Admit.Bad_Sequence)
}

@(test)
outcome_mapping_rows :: proc(t: ^testing.T) {
	done := Scalars{reason = .Completed, cleanup = .Succeeded, turn_ran = true, terminal_receipt = true}
	m := map_outcome(done)
	testing.expect(t, m.outcome == .Success && m.effects == .None_Outstanding)

	m = map_outcome(Scalars{reason = .Provider_Refused, cleanup = .Unnecessary, turn_ran = true, terminal_receipt = true})
	testing.expect(t, m.outcome == .Refused && m.effects == .None_Outstanding, "provider overflow is a refusal")

	// ran but no definitive receipt
	m = map_outcome(Scalars{reason = .Failed, cleanup = .Succeeded, turn_ran = true})
	testing.expect(t, m.outcome == .Failed && m.effects == .Unknown)
	// unknown outcome overrides a receipt
	m = map_outcome(Scalars{reason = .Failed, cleanup = .Succeeded, unknown_outcome = true, terminal_receipt = true})
	testing.expect_value(t, m.effects, rc.Effects_State.Unknown)
	// unobserved or failed cleanup is unknown
	for c in ([]Cleanup_Class{.Unobserved, .Failed}) {
		m = map_outcome(Scalars{reason = .Cancelled, cleanup = c, terminal_receipt = true})
		testing.expect(t, m.outcome == .Cancelled && m.effects == .Unknown)
	}
	m = map_outcome(Scalars{reason = .Timed_Out, cleanup = .Succeeded, terminal_receipt = true})
	testing.expect_value(t, m.outcome, rc.Outcome.Timeout)
	// unmapped values are total and unknown
	m = map_outcome(Scalars{reason = Reason_Class(200), cleanup = Cleanup_Class(200), terminal_receipt = true})
	testing.expect(t, m.outcome == .Internal && m.effects == .Unknown)
	m = map_outcome(Scalars{reason = .Other, cleanup = .Succeeded, terminal_receipt = true})
	testing.expect_value(t, m.outcome, rc.Outcome.Internal)
}

@(private)
good_facts :: proc() -> Stop_Facts {
	return Stop_Facts{
		stop_confirmed = true, effects_safe = true, next_eligible = true,
		old_attempt = 1, attempt_bound = 3, allowance_used = 0, max_replacements = 1,
		root_used = 1, root_limit = 3,
	}
}

@(test)
replacement_requires_every_condition :: proc(t: ^testing.T) {
	testing.expect_value(t, replacement_allowed(good_facts()), Deny.None)
	f := good_facts()
	f.stop_confirmed = false
	testing.expect_value(t, replacement_allowed(f), Deny.Not_Confirmed)
	f = good_facts()
	f.effects_safe = false
	testing.expect_value(t, replacement_allowed(f), Deny.Unsafe_Effects)
	f = good_facts()
	f.next_eligible = false
	testing.expect_value(t, replacement_allowed(f), Deny.Not_Eligible)
	f = good_facts()
	f.old_attempt = 3
	testing.expect_value(t, replacement_allowed(f), Deny.Attempt_Bound)
	f = good_facts()
	f.allowance_used = 1
	testing.expect_value(t, replacement_allowed(f), Deny.Allowance)
	f = good_facts()
	f.root_used = 3
	testing.expect_value(t, replacement_allowed(f), Deny.Root_Limit)
}

@(test)
cancel_and_deadline_dominate_replacement :: proc(t: ^testing.T) {
	f := good_facts()
	f.cancelled, f.expired, f.latched = true, true, true
	f.stop_confirmed, f.effects_safe = false, false
	testing.expect_value(t, replacement_allowed(f), Deny.Cancelled)
	f.cancelled = false
	testing.expect_value(t, replacement_allowed(f), Deny.Expired)
	f.expired = false
	testing.expect_value(t, replacement_allowed(f), Deny.Latched)
}

@(test)
replacement_boundaries_allow_the_last_fresh_slot :: proc(t: ^testing.T) {
	f := good_facts()
	f.old_attempt = f.attempt_bound - 1
	f.allowance_used = f.max_replacements - 1
	f.root_used = f.root_limit - 1
	testing.expect_value(t, replacement_allowed(f), Deny.None)
	// A zero allowance never permits a successor.
	f = good_facts()
	f.max_replacements = 0
	testing.expect_value(t, replacement_allowed(f), Deny.Allowance)
	f = good_facts()
	f.root_limit = 0
	f.root_used = 0
	testing.expect_value(t, replacement_allowed(f), Deny.Root_Limit)
	f = good_facts()
	f.attempt_bound = 0
	f.old_attempt = 0
	testing.expect_value(t, replacement_allowed(f), Deny.Attempt_Bound)
}

@(test)
unconfirmed_stop_precedes_uncertainty_and_bounds :: proc(t: ^testing.T) {
	f := good_facts()
	f.stop_confirmed, f.effects_safe, f.next_eligible = false, false, false
	f.allowance_used, f.root_used, f.old_attempt = 9, 9, 9
	testing.expect_value(t, replacement_allowed(f), Deny.Not_Confirmed)
	f.stop_confirmed = true
	testing.expect_value(t, replacement_allowed(f), Deny.Unsafe_Effects)
	f.effects_safe = true
	testing.expect_value(t, replacement_allowed(f), Deny.Not_Eligible)
	f.next_eligible = true
	testing.expect_value(t, replacement_allowed(f), Deny.Attempt_Bound)
	f.old_attempt = 1
	testing.expect_value(t, replacement_allowed(f), Deny.Allowance)
	f.allowance_used = 0
	testing.expect_value(t, replacement_allowed(f), Deny.Root_Limit)
}

@(test)
latch_blocks_even_a_confirmed_safe_stop :: proc(t: ^testing.T) {
	f := good_facts()
	f.latched = true
	testing.expect_value(t, replacement_allowed(f), Deny.Latched)
}

@(test)
policy_deadline_edges :: proc(t: ^testing.T) {
	_, st := request_policy_text("299", "1", 300_000)
	testing.expect_value(t, st, Pair_Status.Ok)
	_, st = request_policy_text("300", "1", 300_000)
	testing.expect_value(t, st, Pair_Status.Budget)
	_, st = request_policy_text("5", "1", fr.MAX_DEADLINE_MS + 1)
	testing.expect_value(t, st, Pair_Status.Budget)
	p, st2 := request_policy_text("1", "0", 300_000)
	testing.expect(t, st2 == .Ok && p.check_ms == 1000 && p.stall_ms == 1000)
}

@(test)
generation_is_checked_before_key_and_sequence :: proc(t: ^testing.T) {
	b := bound_of()
	ev := Evidence{kind = .Output, generation = 9, key = key_of(9), seq = 99, text_len = 1}
	_, a := admit(b, ev, 1)
	testing.expect_value(t, a, Admit.Stale_Generation)
	ev.generation = 3
	_, a = admit(b, ev, 1)
	testing.expect_value(t, a, Admit.Stale_Key)
}
