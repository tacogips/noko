#+test
package partialbudget

import "core:testing"

@(private = "file")
at :: proc(t: u64) -> Sample {
	return {wall_ms = 1000 + t, mono_ms = 500 + t, epoch = 1, ok = true}
}

@(private = "file")
admitted :: proc(limit: u32, budget, backoff: u64) -> State {
	s, _ := apply({}, {op = .Admit, at = at(0), generation = 1, limit = limit, budget_ms = budget,
		parent_ms = budget, max_budget_ms = 100_000, backoff_ms = backoff, max_retry_after_ms = 10_000})
	return s
}

@(private = "file")
dispatch :: proc(s: State, t: u64) -> (State, Result) {
	return apply(s, {op = .Dispatch, at = at(t), generation = s.generation, ordinal = s.ticket})
}

// One call that reports and joins at the same instant.
@(private = "file")
reply :: proc(s: State, t: u64, kind: Kind, applied: u8, retry_ms: u64 = 0) -> State {
	next, _ := apply(s, {op = .Observe, at = at(t), generation = s.generation, ordinal = s.spent,
		kind = kind, applied = applied, retry = retry_ms == 0 ? .Absent : .Value, retry_after_ms = retry_ms})
	next, _ = apply(next, {op = .Join, at = at(t), generation = next.generation, ordinal = next.spent, cleanup_ok = true})
	return next
}

@(test)
throttle_waits_the_longer_delay_once :: proc(t: ^testing.T) {
	for pair in ([2][2]u64{{500, 3000}, {3000, 500}}) {
		s := admitted(2, 10_000, pair[0])
		s, _ = dispatch(s, 0)
		s = reply(s, 0, .Untouched_Transient, 0, pair[1])
		testing.expect_value(t, residual_ms(s), 3000)
		early, r := dispatch(s, 2999)
		testing.expect_value(t, r, Result.Waiting)
		testing.expect_value(t, early.spent, 1)
		s, r = dispatch(early, 3000)
		testing.expect_value(t, r, Result.Ok)
		s = reply(s, 3000, .Success, PARTS)
		testing.expect(t, s.accepted && s.spent == 2 && s.effect == .Applied)
	}
}

@(test)
equal_remaining_time_refuses_without_a_ticket :: proc(t: ^testing.T) {
	for budget in ([3]u64{2999, 3000, 3001}) {
		s := admitted(2, budget, 500)
		s, _ = dispatch(s, 0)
		s = reply(s, 0, .Untouched_Transient, 0, 3000)
		if budget <= 3000 {
			testing.expect(t, s.phase == .Closed && s.stop == .Delay_Does_Not_Fit && s.ticket == 0)
		} else {
			s, _ = dispatch(s, 3000)
			testing.expect(t, s.spent == 2 && remaining_ms(s) == 1)
		}
	}
}

@(test)
one_attempt_never_waits :: proc(t: ^testing.T) {
	s := admitted(1, 10_000, 500)
	s, _ = dispatch(s, 0)
	s = reply(s, 0, .Untouched_Transient, 0)
	testing.expect(t, s.phase == .Closed && s.stop == .Attempts_Exhausted && s.effect == .Not_Applied)
}

@(test)
partial_or_unreadable_effects_stay_fenced :: proc(t: ^testing.T) {
	for kind in ([4]Kind{.Untouched_Transient, .Disconnected, .Unreadable, .Success}) {
		s := admitted(3, 10_000, 0)
		s, _ = dispatch(s, 0)
		s = reply(s, 0, kind, 1)
		testing.expect(t, s.phase == .Closed && s.effect == .Unknown && !s.accepted && s.spent == 1)
		_, r := apply(s, {op = .Dispatch, at = at(1), generation = 1, ordinal = 2})
		testing.expect_value(t, r, Result.Stale)
		_, r = apply(s, {op = .Admit, at = at(1), generation = 1, limit = 1, budget_ms = 1, parent_ms = 1, max_budget_ms = 1})
		testing.expect_value(t, r, Result.Stale)
	}
}

@(test)
stops_are_sticky_and_distinct :: proc(t: ^testing.T) {
	base := admitted(2, 1000, 0)
	cases := [6]struct {
		sample:    Sample,
		cancelled: bool,
		stop:      Stop,
	}{
		{at(1000), false, .Expired},
		{{wall_ms = 5000, mono_ms = 501, epoch = 1, ok = true}, false, .Expired},
		{{wall_ms = 999, mono_ms = 501, epoch = 1, ok = true}, false, .Clock_Regressed},
		{{wall_ms = 1000, mono_ms = 1500, epoch = 1, ok = true}, false, .Expired}, // frozen wall
		{{wall_ms = 1001, mono_ms = 501, epoch = 2, ok = true}, false, .Epoch_Changed},
		{at(1), true, .Cancelled},
	}
	for c in cases {
		s, r := apply(base, {op = .Check, at = c.sample, generation = 1, cancelled = c.cancelled})
		testing.expect_value(t, r, Result.Stopped)
		testing.expect_value(t, s.stop, c.stop)
		testing.expect(t, s.phase == .Closed && s.ticket == 0)
		s, r = apply(s, {op = .Dispatch, at = at(1), generation = 1, ordinal = 1})
		testing.expect(t, r == .Stale && s.spent == 0)
	}
}

@(test)
reopen_needs_continuity_and_fences_dispatch :: proc(t: ^testing.T) {
	queued := admitted(2, 10_000, 0)
	queued, _ = dispatch(queued, 0)
	queued = reply(queued, 0, .Untouched_Transient, 0, 3000)
	trusted, _ := apply(queued, {op = .Reopen, at = at(1000), generation = 2, history_continuous = true, cancel_continuous = true})
	testing.expect(t, residual_ms(trusted) == 2000 && trusted.spent == 1)
	stale, r := apply(trusted, {op = .Dispatch, at = at(3000), generation = 1, ordinal = 2})
	testing.expect(t, r == .Stale && stale.spent == 1)
	cold, _ := apply(queued, {op = .Reopen, at = at(1000), generation = 2, cancel_continuous = true})
	testing.expect_value(t, cold.stop, Stop.Clock_Lost)
	deaf, _ := apply(queued, {op = .Reopen, at = at(1000), generation = 2, history_continuous = true})
	testing.expect_value(t, deaf.stop, Stop.Cancel_Source_Lost)
	flying := admitted(2, 10_000, 0)
	flying, _ = dispatch(flying, 0)
	flying, _ = apply(flying, {op = .Reopen, at = at(1), generation = 2, history_continuous = true, cancel_continuous = true})
	testing.expect(t, flying.effect == .Unknown && flying.phase == .Closed && !flying.joined && flying.spent == 1)
}

@(test)
late_and_duplicate_success_never_publish_twice :: proc(t: ^testing.T) {
	s := admitted(2, 1000, 0)
	s, _ = dispatch(s, 0)
	s, _ = apply(s, {op = .Check, at = at(1000), generation = 1})
	testing.expect(t, s.stop == .Expired && !s.joined && s.phase == .Dispatched)
	late := Event{op = .Observe, at = at(1001), generation = 1, ordinal = 1, kind = .Success, applied = PARTS}
	s, _ = apply(s, late)
	again, r := apply(s, late)
	testing.expect(t, r == .Ignored && again == s && !s.joined)
	s, _ = apply(s, {op = .Join, at = at(1002), generation = 1, ordinal = 1, cleanup_ok = true})
	testing.expect(t, s.joined && !s.accepted && s.effect == .Applied)
	_, r = apply(s, late)
	testing.expect_value(t, r, Result.Stale)
}

@(test)
bad_retry_after_and_failed_cleanup_refuse :: proc(t: ^testing.T) {
	s := admitted(2, 100_000, 0)
	s, _ = dispatch(s, 0)
	over := reply(s, 0, .Untouched_Transient, 0, 10_001)
	testing.expect_value(t, over.stop, Stop.Bad_Retry_After)
	held, _ := apply(s, {op = .Join, at = at(0), generation = 1, ordinal = 1})
	testing.expect(t, held.effect == .Unknown && !held.joined && held.phase == .Closed)
}

// The same vectors are checked by proofs/PartialBudget.lean.
@(test)
retry_predicate_boundary_vectors :: proc(t: ^testing.T) {
	f := Retry_Facts{joined = true, not_applied = true, spent = 1, limit = 2, delay_ms = 3000, remaining_ms = 3000}
	testing.expect(t, !retry_allowed(f))
	f.remaining_ms = 2999
	testing.expect(t, !retry_allowed(f))
	f.remaining_ms = 3001
	testing.expect(t, retry_allowed(f))
	f.spent = 2
	testing.expect(t, !retry_allowed(f))
}
