#+test
package modelswitch

import "core:testing"

// The step mask spans two u64 words: bits 63/64 and 127 must behave like any
// other step, and 128 must be outside every plan.
@(test)
test_mask_word_boundaries :: proc(t: ^testing.T) {
	plan := plan_of(MAX_STEPS)
	h, r := propose({}, 0, only(63, 64, 127), .Alternate, 3, {}, plan, false)
	testing.expect_value(t, r.outcome, Outcome.Appended)
	testing.expect_value(t, mask_count(r.changed), 3)
	for s in ([]u32{63, 64, 127}) {
		testing.expect_value(t, choose(h, s, 4), Target.Alternate)
	}
	testing.expect_value(t, choose(h, 62, 4), Target.Base)
	testing.expect_value(t, choose(h, 65, 4), Target.Base)

	// Step 128 is not representable: never selected, never in a plan.
	m: Mask
	testing.expect(t, !mask_set(&m, MAX_STEPS), "step 128 must not be settable")
	testing.expect(t, mask_empty(m), "failed set must not touch the mask")
	_, r = propose(h, 1, only(128), .Base, 4, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Invalid)
}

// Switching back: the Dispatch uses the last request anchored below it, so a
// dispatch between two requests sees the earlier one and a later dispatch
// sees the revert to the sealed base.
@(test)
test_revert_orders_by_anchor :: proc(t: ^testing.T) {
	plan := plan_of(2)
	h, _ := propose({}, 0, only(0), .Alternate, 5, {}, plan, false)
	h, _ = propose(h, 1, only(0), .Base, 9, {}, plan, false)
	testing.expect_value(t, choose(h, 0, 7), Target.Alternate)
	testing.expect_value(t, choose(h, 0, 9), Target.Alternate) // anchor 9 not yet visible
	testing.expect_value(t, choose(h, 0, 10), Target.Base)
	testing.expect_value(t, desired(h, 0), Target.Base)

	// Dispatches at 7 and 12: first used request 1, second used the revert.
	e, first, _ := project(h, 0, 0, {7, 12}, false)
	testing.expect_value(t, e, Effect.Dispatched)
	testing.expect_value(t, first, u64(7))
	e, first, _ = project(h, 1, 0, {7, 12}, false)
	testing.expect_value(t, e, Effect.Dispatched)
	testing.expect_value(t, first, u64(12))
}

// A Duplicate answer is the original result, including which bits changed at
// the time, even when a later request has since changed the same step.
@(test)
test_duplicate_reports_original_changed_bits :: proc(t: ^testing.T) {
	plan := plan_of(2)
	h, first := propose({}, 0, only(0, 1), .Alternate, 5, {}, plan, false)
	h, _ = propose(h, 1, only(1), .Base, 6, {}, plan, false)
	h2, dup := propose(h, 0, only(0, 1), .Alternate, 99, {}, plan, false)
	testing.expect_value(t, dup.outcome, Outcome.Duplicate)
	testing.expect_value(t, dup.revision, first.revision)
	testing.expect_value(t, dup.changed, first.changed)
	testing.expect(t, h2 == h, "duplicate must not mutate")
	// Same expected revision, same mask, different target is stale, not a retry.
	_, r := propose(h, 0, only(0, 1), .Base, 99, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Stale)
}

// Every refusal path returns the input history bit-for-bit.
@(test)
test_all_refusals_are_pure :: proc(t: ^testing.T) {
	plan := plan_of(2)
	h, _ := propose({}, 0, only(0), .Alternate, 5, {}, plan, false)
	cases := [?]struct {
		expected: u32,
		mask:     Mask,
		target:    Target,
		anchor:   u64,
		terminal: bool,
		want:     Refusal,
	} {
		{1, only(1), .Alternate, 6, true, .Terminal},
		{1, {}, .Alternate, 6, false, .Invalid},
		{1, only(9), .Alternate, 6, false, .Invalid},
		{1, only(1), .Alternate, 4, false, .Invalid},
		{2, only(1), .Alternate, 6, false, .Future},
		{0, only(1), .Alternate, 6, false, .Stale},
		{1, only(0), .Alternate, 6, false, .No_Op},
	}
	for c in cases {
		after, r := propose(h, c.expected, c.mask, c.target, c.anchor, {}, plan, c.terminal)
		testing.expect_value(t, r.outcome, Outcome.Refused)
		testing.expect_value(t, r.refusal, c.want)
		testing.expect(t, after == h, "refusal must not mutate history")
	}
}
