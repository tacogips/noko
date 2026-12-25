#+test
package modelswitch

import "core:testing"

@(private)
plan_of :: proc(n: u32) -> Mask {
	m: Mask
	for i in u32(0) ..< n {
		mask_set(&m, i)
	}
	return m
}

@(private)
only :: proc(steps: ..u32) -> Mask {
	m: Mask
	for s in steps {
		mask_set(&m, s)
	}
	return m
}

@(test)
test_choose_is_strictly_below_dispatch :: proc(t: ^testing.T) {
	h: History
	plan := plan_of(4)
	h2, r := propose(h, 0, only(1), .Alternate, 10, {}, plan, false)
	testing.expect_value(t, r.outcome, Outcome.Appended)
	testing.expect_value(t, r.revision, u32(1))
	// Anchor equal to Dispatch revision is NOT visible: the decision was
	// already taken at that revision.
	testing.expect_value(t, choose(h2, 1, 10), Target.Base)
	testing.expect_value(t, choose(h2, 1, 11), Target.Alternate)
	testing.expect_value(t, choose(h2, 0, 99), Target.Base)
	testing.expect_value(t, choose(h2, 1, 9), Target.Base)
}

@(test)
test_cas_retry_idempotent_and_stale :: proc(t: ^testing.T) {
	plan := plan_of(3)
	h, r1 := propose({}, 0, only(0, 2), .Alternate, 5, {}, plan, false)
	testing.expect_value(t, r1.outcome, Outcome.Appended)
	h2, r2 := propose(h, 1, only(1), .Alternate, 6, {}, plan, false)
	testing.expect_value(t, r2.revision, u32(2))
	// Retry of the first request after an intervening one returns the original.
	h3, r3 := propose(h2, 0, only(0, 2), .Alternate, 7, {}, plan, false)
	testing.expect_value(t, r3.outcome, Outcome.Duplicate)
	testing.expect_value(t, r3.revision, u32(1))
	testing.expect(t, h3 == h2, "duplicate must not mutate")
	// Conflicting stale and future.
	_, r4 := propose(h2, 0, only(0), .Base, 7, {}, plan, false)
	testing.expect_value(t, r4.refusal, Refusal.Stale)
	_, r5 := propose(h2, 3, only(0), .Base, 7, {}, plan, false)
	testing.expect_value(t, r5.refusal, Refusal.Future)
}

@(test)
test_refusals_leave_history_unchanged :: proc(t: ^testing.T) {
	plan := plan_of(2)
	h, _ := propose({}, 0, only(0), .Alternate, 5, {}, plan, false)
	// Terminal wins over deduplication.
	h1, r := propose(h, 0, only(0), .Alternate, 6, {}, plan, true)
	testing.expect_value(t, r.refusal, Refusal.Terminal)
	testing.expect(t, h1 == h, "terminal")
	_, r = propose(h, 1, only(0), .Alternate, 6, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.No_Op)
	_, r = propose(h, 1, {}, .Base, 6, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Invalid)
	_, r = propose(h, 1, only(5), .Base, 6, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Invalid)
	_, r = propose(h, 1, only(1), .Alternate, 4, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Invalid)
}

@(test)
test_exhaustion :: proc(t: ^testing.T) {
	plan := plan_of(1)
	h: History
	for i in 0 ..< MAX_REQUESTS {
		target := Target.Alternate if i % 2 == 0 else Target.Base
		next, r := propose(h, u32(i), only(0), target, u64(i), {}, plan, false)
		testing.expect_value(t, r.outcome, Outcome.Appended)
		h = next
	}
	_, r := propose(h, MAX_REQUESTS, only(0), .Alternate, 1000, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Exhausted)
}

@(test)
test_projection_effects :: proc(t: ^testing.T) {
	plan := plan_of(3)
	h, _ := propose({}, 0, only(0, 1), .Alternate, 5, {}, plan, false)
	h, _ = propose(h, 1, only(1), .Base, 8, {}, plan, false)
	// Step 0: dispatched at 6 after anchor 5.
	e, first, has := project(h, 0, 0, {2, 6}, false)
	testing.expect_value(t, e, Effect.Dispatched)
	testing.expect_value(t, first, u64(6))
	testing.expect(t, has, "has first")
	// Step 1: request 1 pending is superseded by request 2 before use.
	e, _, _ = project(h, 0, 1, {}, false)
	testing.expect_value(t, e, Effect.Superseded)
	// Request 2 on step 1 is pending, then unused at terminal.
	e, _, _ = project(h, 1, 1, {}, false)
	testing.expect_value(t, e, Effect.Pending)
	e, _, _ = project(h, 1, 1, {}, true)
	testing.expect_value(t, e, Effect.Unused)
	// An in-flight dispatch at the anchor revision keeps the old model.
	e, first, _ = project(h, 0, 0, {5}, false)
	testing.expect_value(t, e, Effect.Pending)
	testing.expect_value(t, first, u64(0))
	// Unselected step.
	e, _, _ = project(h, 0, 2, {6}, false)
	testing.expect_value(t, e, Effect.Unchanged)
}

@(test)
test_unchanged_bits_do_not_supersede :: proc(t: ^testing.T) {
	plan := plan_of(2)
	h0, _ := propose({}, 0, only(0), .Alternate, 5, {}, plan, false)
	// Mixed: step 0 is already alternate (unchanged), step 1 changes.
	h, r := propose(h0, 1, only(0, 1), .Alternate, 6, {}, plan, false)
	testing.expect_value(t, r.outcome, Outcome.Appended)
	testing.expect_value(t, mask_count(r.changed), 1)
	e, _, _ := project(h, 0, 0, {}, false)
	testing.expect_value(t, e, Effect.Pending)
	e, _, _ = project(h, 1, 0, {}, false)
	testing.expect_value(t, e, Effect.Unchanged)
}

@(test)
test_dispatch_after_unchanged_mixed_request_is_dispatched :: proc(t: ^testing.T) {
	plan := plan_of(2)
	h0, _ := propose({}, 0, only(0), .Alternate, 2, {}, plan, false)
	h, r := propose(h0, 1, only(0, 1), .Alternate, 3, {}, plan, false)
	testing.expect_value(t, r.outcome, Outcome.Appended)
	e, first, _ := project(h, 0, 0, {4}, false)
	testing.expect_value(t, e, Effect.Dispatched)
	testing.expect_value(t, first, u64(4))
	e, _, _ = project(h, 1, 0, {4}, false)
	testing.expect_value(t, e, Effect.Unchanged)
	e, _, _ = project(h, 1, 1, {4}, false)
	testing.expect_value(t, e, Effect.Dispatched)
}
