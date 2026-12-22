package modelswitch

import "core:testing"

@(private)
cat3 :: proc() -> Catalog {
	c, _ := catalog_make({.Agy, .Claude, .Codex}, .Codex)
	return c
}

@(test)
test_catalog_is_closed_canonical_and_requires_member_default :: proc(t: ^testing.T) {
	c, ok := catalog_make({.Agy, .Claude}, .Agy)
	testing.expect(t, ok, "two entries")
	testing.expect_value(t, c.count, u8(2))
	testing.expect_value(t, c.ids[0], Profile_ID.Claude)
	testing.expect_value(t, c.ids[1], Profile_ID.Agy)
	_, ok = catalog_make({.Claude}, .Codex)
	testing.expect(t, !ok, "default must be a member")
	_, ok = catalog_make({.Claude, .Claude}, .Claude)
	testing.expect(t, !ok, "duplicates")
	_, ok = catalog_make({}, .Claude)
	testing.expect(t, !ok, "empty")
	_, ok = catalog_make({.None}, .None)
	testing.expect(t, !ok, "none")
	_, ok = profile_parse("claude-sonnet-5-6")
	testing.expect(t, !ok, "model names are not IDs")
	_, ok = profile_parse("claude-sonnet-5-5")
	testing.expect(t, !ok, "earlier model names are not IDs")
	spec, sok := profile_spec(.Agy)
	testing.expect(t, sok && spec.model == "gemini-4-neon" && spec.effort == .Unset, "agy tuple")
	spec, sok = profile_spec(.Codex)
	testing.expect(t, sok && spec.adapter == .Codex && spec.effort == .Medium, "codex tuple")
	spec, sok = profile_spec(.Claude)
	testing.expect(t, sok && spec.adapter == .Claude_Code && spec.model == "claude-sonnet-5-6" && spec.effort == .Medium, "claude tuple")
}

@(test)
test_profile_default_applies_to_all_agents_at_revision_zero :: proc(t: ^testing.T) {
	c := cat3()
	h, ok := profile_history(c)
	testing.expect(t, ok, "history")
	tc, _ := catalog_target(c, .Codex)
	for s in u32(0) ..< 5 {
		testing.expect_value(t, desired(h, s), tc)
		testing.expect_value(t, choose(h, s, 100), tc)
	}
}

@(test)
test_profile_atomic_mask_and_strict_dispatch_stability :: proc(t: ^testing.T) {
	c := cat3()
	plan := plan_of(4)
	h0, _ := profile_history(c)
	tagy, _ := catalog_target(c, .Agy)
	tcodex, _ := catalog_target(c, .Codex)
	h1, r := propose_profile(h0, c, 0, only(1, 3), tagy, 9, {}, plan, false)
	testing.expect_value(t, r.outcome, Outcome.Appended)
	testing.expect_value(t, mask_count(r.changed), 2)
	testing.expect_value(t, desired(h1, 1), tagy)
	testing.expect_value(t, desired(h1, 3), tagy)
	testing.expect_value(t, desired(h1, 0), tcodex)
	testing.expect_value(t, desired(h1, 2), tcodex)
	// Equal anchor is legal and invisible to a dispatch at that revision.
	testing.expect_value(t, choose(h1, 1, 9), tcodex)
	testing.expect_value(t, choose(h1, 1, 10), tagy)
	h2, r2 := propose_profile(h1, c, 1, only(1), tcodex, 9, {}, plan, false)
	testing.expect_value(t, r2.outcome, Outcome.Appended)
	testing.expect_value(t, choose(h2, 1, 9), tcodex)
	testing.expect_value(t, choose(h2, 1, 10), tcodex)
	testing.expect_value(t, choose(h2, 3, 10), tagy)
}

@(test)
test_profile_exact_retry_survives_later_rows_exhaustion_and_terminal :: proc(t: ^testing.T) {
	c := cat3()
	plan := plan_of(2)
	h, _ := profile_history(c)
	r: Result
	tagy, _ := catalog_target(c, .Agy)
	tcl, _ := catalog_target(c, .Claude)
	h, r = propose_profile(h, c, 0, only(0), tagy, 5, {}, plan, false)
	first := h
	for i in u32(1) ..< MAX_REQUESTS {
		tg := tcl if i % 2 == 1 else tagy
		h, r = propose_profile(h, c, i, only(0), tg, 5 + u64(i), {}, plan, false)
		testing.expect_value(t, r.outcome, Outcome.Appended)
	}
	testing.expect_value(t, h.count, u32(MAX_REQUESTS))
	_, r = propose_profile(h, c, 64, only(0), tagy, 100, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Exhausted)
	_, r = propose_profile(h, c, 0, only(0), tagy, 100, {}, plan, true)
	testing.expect_value(t, r.outcome, Outcome.Duplicate)
	testing.expect_value(t, r.revision, u32(1))
	_ = first
	_, r = propose_profile(h, c, 0, only(0), tcl, 100, {}, plan, true)
	testing.expect_value(t, r.refusal, Refusal.Stale)
	_, r = propose_profile(h, c, 65, only(0), tcl, 100, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Future)
}

@(test)
test_profile_refusals_change_nothing :: proc(t: ^testing.T) {
	c, _ := catalog_make({.Claude, .Codex}, .Claude)
	plan := plan_of(3)
	h0, _ := profile_history(c)
	cases := [?]struct {
		expected: u32,
		mask:     Mask,
		target:   Target,
		terminal: bool,
		want:     Refusal,
	} {
		{0, {}, .Alternate, false, .Invalid},
		{0, only(7), .Alternate, false, .Invalid},
		{0, only(0), .Third, false, .Invalid}, // target outside the two-entry catalog
		{0, only(0), .Base, false, .No_Op}, // default already claude
		{1, only(0), .Alternate, false, .Future},
		{0, only(0), .Alternate, true, .Terminal},
		{0, only(0, 1), .Base, false, .No_Op},
	}
	for cs in cases {
		h, r := propose_profile(h0, c, cs.expected, cs.mask, cs.target, 5, {}, plan, cs.terminal)
		testing.expect_value(t, r.outcome, Outcome.Refused)
		testing.expect_value(t, r.refusal, cs.want)
		testing.expect(t, h == h0, "unchanged")
	}
	// A partly redundant mask still changes only the steps that differ.
	h1, _ := propose_profile(h0, c, 0, only(1), .Alternate, 5, {}, plan, false)
	h2, r := propose_profile(h1, c, 1, only(0, 1), .Alternate, 6, {}, plan, false)
	testing.expect_value(t, r.outcome, Outcome.Appended)
	testing.expect_value(t, mask_count(r.changed), 1)
	testing.expect(t, mask_has(r.changed, 0), "step 0 changed")
	// Anchor moving backwards is invalid.
	_, r = propose_profile(h2, c, 2, only(2), .Alternate, 5, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Invalid)
}

@(test)
test_legacy_propose_unchanged_by_profile_mode :: proc(t: ^testing.T) {
	plan := plan_of(2)
	h, _ := propose({}, 0, only(0), .Alternate, 5, {}, plan, false)
	// Legacy still refuses a terminal head before deduplication and
	// never accepts a third slot.
	_, r := propose(h, 0, only(0), .Alternate, 6, {}, plan, true)
	testing.expect_value(t, r.refusal, Refusal.Terminal)
	_, r = propose(h, 1, only(1), .Third, 6, {}, plan, false)
	testing.expect_value(t, r.refusal, Refusal.Invalid)
	testing.expect_value(t, h.default_target, Target.Base)
}
