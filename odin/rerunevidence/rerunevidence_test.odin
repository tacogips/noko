#+test
package rerunevidence

import "core:testing"

att :: proc(rev: u64, step, item, attempt: u32, outcome: Outcome, tag: u8) -> Attempt {
	d: [32]u8
	d[0] = tag
	return Attempt{revision = rev, instance = {step, 1, item}, attempt = attempt, serial = u32(rev), outcome = outcome, ref_size = 4, ref_digest = d}
}

@(test)
join_carries_two_distinct_origins_in_declaration_order :: proc(t: ^testing.T) {
	// Workers complete in reverse. Declaration order still wins.
	h := []Attempt{att(1, 2, 1, 1, .Success, 9), att(2, 2, 0, 1, .Success, 7)}
	slots := []Instance{{2, 1, 0}, {2, 1, 1}}
	out: [2]Origin
	n, d := decide(h, slots, out[:])
	testing.expect(t, d.ok && n == 2)
	testing.expect_value(t, out[0].attempt.ref_digest[0], 7)
	testing.expect_value(t, out[1].attempt.ref_digest[0], 9)
	testing.expect(t, out[0].attempt.ref_digest != out[1].attempt.ref_digest)
}

@(test)
latest_failure_shadows_older_success :: proc(t: ^testing.T) {
	slots := []Instance{{2, 1, 0}}
	out: [1]Origin
	for o in ([?]Outcome{.Failure, .Open, .Revoked, .Uncertain}) {
		h := []Attempt{att(1, 2, 0, 1, .Success, 1), att(2, 2, 0, 2, o, 2)}
		n, d := decide(h, slots, out[:])
		testing.expect(t, !d.ok && n == 0)
		who, can := selectable_producer(d)
		testing.expect(t, can && who == slots[0])
	}
	h := []Attempt{att(1, 2, 0, 1, .Failure, 1), att(2, 2, 0, 2, .Success, 2)}
	_, d := decide(h, slots, out[:])
	testing.expect(t, d.ok)
}

@(test)
blocker_choice_prefers_failure_and_keeps_first_tie :: proc(t: ^testing.T) {
	a, b, c := Instance{2, 1, 0}, Instance{2, 1, 1}, Instance{2, 1, 2}
	h := []Attempt{att(1, 2, 0, 1, .Revoked, 1), att(2, 2, 1, 1, .Failure, 2), att(3, 2, 2, 1, .Failure, 3)}
	best, ok := prefer_blocker(h, []Instance{a, b, c})
	testing.expect(t, ok && best == b)
	best, ok = prefer_blocker(h, []Instance{c, b})
	testing.expect(t, ok && best == c)
	_, ok = prefer_blocker(h, []Instance{{9, 0, 0}})
	testing.expect(t, !ok)
	_, ok = prefer_blocker([]Attempt{att(1, 2, 0, 1, .Success, 1)}, []Instance{a})
	testing.expect(t, !ok)
}

@(test)
disclosure_needs_visibility_and_a_publishable_reason :: proc(t: ^testing.T) {
	top := max(u32)
	for reason in Reason {
		d := Decision{reason = reason, blocking = {top, 0, top}}
		publishable := reason == .Latest_Failed || reason == .Latest_Revoked
		hidden, shown := disclose(d, false)
		testing.expect(t, !shown && hidden == Blocker{})
		got, ok := disclose(d, true)
		testing.expect_value(t, ok, publishable)
		testing.expect(t, got == (Blocker{{top, 0, top}, reason} if publishable else Blocker{}))
		accepted := d
		accepted.ok = true
		_, ok = disclose(accepted, true)
		testing.expect(t, !ok)
	}
}

// The boundary vectors of the Lean blocker theorems.
@(test)
newer_failure_after_a_successful_prefix_blocks_exactly :: proc(t: ^testing.T) {
	h := []Attempt{att(1, 2, 0, 1, .Success, 1), att(2, 2, 1, 1, .Success, 2), att(3, 2, 1, 2, .Failure, 3)}
	slots := []Instance{{2, 1, 0}, {2, 1, 1}}
	out: [2]Origin
	n, d := decide(h, slots, out[:])
	testing.expect(t, !d.ok && n == 0)
	got, shown := disclose(d, true)
	testing.expect(t, shown && got == Blocker{slots[1], .Latest_Failed})
	_, shown = disclose(d, false)
	testing.expect(t, !shown)
}

@(test)
missing_duplicate_and_disordered_are_refused :: proc(t: ^testing.T) {
	out: [2]Origin
	d: Decision
	h :=[]Attempt{att(1, 2, 0, 1, .Success, 1)}
	_, d = decide(h, []Instance{{2, 1, 0}, {2, 1, 0}}, out[:])
	testing.expect_value(t, d.reason, Reason.Duplicate_Slot)
	_, d = decide(h, nil, out[:])
	testing.expect_value(t, d.reason, Reason.No_Slots)
	bad := []Attempt{att(2, 2, 0, 1, .Success, 1), att(1, 2, 1, 1, .Success, 1)}
	_, d = decide(bad, []Instance{{2, 1, 0}}, out[:])
	testing.expect_value(t, d.reason, Reason.Disordered)
	same := []Attempt{att(1, 2, 0, 2, .Success, 1), att(2, 2, 0, 2, .Failure, 1)}
	_, d = decide(same, []Instance{{2, 1, 0}}, out[:])
	testing.expect_value(t, d.reason, Reason.Disordered)
	_, d = decide(h, []Instance{{2, 1, 0}, {2, 1, 1}}, out[:1])
	testing.expect_value(t, d.reason, Reason.Too_Many)
}

@(test)
absent_producer_is_missing :: proc(t: ^testing.T) {
	out: [1]Origin
	_, d := decide(nil, []Instance{{2, 1, 0}}, out[:])
	testing.expect_value(t, d.reason, Reason.Missing)
}

@(test)
deliveries_are_fresh_ordered_and_cite_origin :: proc(t: ^testing.T) {
	h := []Attempt{att(1, 2, 0, 1, .Success, 5), att(2, 2, 1, 1, .Success, 5)}
	out: [2]Origin
	n, _ := decide(h, []Instance{{2, 1, 0}, {2, 1, 1}}, out[:])
	ds: [2]Delivery
	m, ok := deliveries(7, 3, out[:n], ds[:])
	testing.expect(t, ok && m == 2)
	// Equal bytes do not merge deliveries.
	testing.expect(t, ds[0].slot != ds[1].slot)
	testing.expect_value(t, ds[0].origin.attempt.revision, 1)
	testing.expect_value(t, ds[1].origin.attempt.revision, 2)
	_, ok = deliveries(3, 3, out[:n], ds[:])
	testing.expect(t, !ok)
	_, ok = deliveries(0, 3, out[:n], ds[:])
	testing.expect(t, !ok)
	swapped := []Origin{out[1], out[0]}
	_, ok = deliveries(7, 3, swapped, ds[:])
	testing.expect(t, !ok)
}

@(test)
imports_add_zero_executions :: proc(t: ^testing.T) {
	recs := []Record{{.Reserve, 1}, {.Import, 0}, {.Import, 0}, {.Dispatch, 2}, {.Dispatch, 2}, {.Accept, 2}}
	c, ok := tally(recs)
	testing.expect(t, ok)
	testing.expect_value(t, c, Counts{reservations = 1, executed = 1, accepted = 1, imports = 2})
	c, ok = tally(recs[:3])
	testing.expect(t, ok && c.executed == 0 && c.imports == 2)
	testing.expect(t, prefix_budget(0, 1, 1, 1, 5, 1))
	testing.expect(t, prefix_budget(1, 1, 2, 2, 5, 1))
	testing.expect(t, !prefix_budget(1, 1, 1, 1, 5, 1))
	testing.expect(t, !prefix_budget(max(u32), 1, 0, max(u32), max(u32), 1))
	testing.expect(t, !prefix_budget(0, 1, 1, 6, 5, 1))
	testing.expect(t, !prefix_budget(0, 1, 1, 5, 5, 2))

	claim := Overlay_Claim{run = 1, head = 7, attempt = 1, step = 2, destination = 3,
		identity = {0 = 1}, definition = {0 = 2}, policy = {0 = 3}, producer = {0 = 4}, input = {0 = 5}, value = {0 = 6}}
	outside := claim
	outside.step, outside.destination = 8, 9
	authority := [?]Overlay_Claim{outside, claim}
	cut := [?]u32{1, 2}
	filtered: [2]Overlay_Claim
	n, filtered_ok := overlay_filter(authority[:], authority[:], cut[:], filtered[:])
	testing.expect(t, filtered_ok && n == 1 && filtered[0] == claim)
	for variation in 0 ..< 12 {
		forged := claim
		switch variation {
		case 0: forged.run += 1
		case 1: forged.head += 1
		case 2: forged.attempt += 1
		case 3: forged.step += 1
		case 4: forged.destination += 1
		case 5: forged.slot += 1
		case 6: forged.identity[0] += 1
		case 7: forged.definition[0] += 1
		case 8: forged.policy[0] += 1
		case 9: forged.producer[0] += 1
		case 10: forged.input[0] += 1
		case 11: forged.value[0] += 1
		}
		input := [1]Overlay_Claim{forged}
		n, filtered_ok = overlay_filter(input[:], authority[:], cut[:], filtered[:])
		testing.expect(t, !filtered_ok && n == 0 && filtered[0] == claim)
	}
	duplicate := [2]Overlay_Claim{claim, claim}
	n, filtered_ok = overlay_filter(duplicate[:], authority[:], cut[:], filtered[:])
	testing.expect(t, !filtered_ok && n == 0 && filtered[0] == claim)

}

@(test)
one_bad_slot_refuses_whole_join_without_partial_carry :: proc(t: ^testing.T) {
	// Slot 0 is good. Slot 1 latest attempt failed after an older success.
	h := []Attempt{att(1, 2, 0, 1, .Success, 1), att(2, 2, 1, 1, .Success, 2), att(3, 2, 1, 2, .Failure, 3)}
	slots := []Instance{{2, 1, 0}, {2, 1, 1}}
	out: [2]Origin
	n, d := decide(h, slots, out[:])
	testing.expect(t, !d.ok && n == 0)
	testing.expect_value(t, d.reason, Reason.Latest_Failed)
	testing.expect_value(t, d.slot, 1)
	who, can := selectable_producer(d)
	testing.expect(t, can && who == slots[1])
	// A missing second producer is also refused and selectable.
	_, d = decide(h[:1], slots, out[:])
	testing.expect_value(t, d.reason, Reason.Missing)
	testing.expect_value(t, d.slot, 1)
	who, can = selectable_producer(d)
	testing.expect(t, can && who == slots[1])
}

@(test)
structural_refusals_name_no_selectable_producer :: proc(t: ^testing.T) {
	for r in ([?]Reason{.None, .No_Slots, .Too_Many, .Duplicate_Slot, .Disordered, .Bad_Depth}) {
		_, can := selectable_producer(Decision{reason = r})
		testing.expect(t, !can)
	}
}

@(test)
latest_attempt_carries_its_own_digest :: proc(t: ^testing.T) {
	// A retry succeeded after an earlier success. The retry digest is carried.
	h := []Attempt{att(1, 2, 0, 1, .Success, 1), att(2, 2, 0, 2, .Success, 2)}
	out: [1]Origin
	n, d := decide(h, []Instance{{2, 1, 0}}, out[:])
	testing.expect(t, d.ok && n == 1)
	testing.expect_value(t, out[0].attempt.attempt, 2)
	testing.expect_value(t, out[0].attempt.ref_digest[0], 2)
}

@(test)
depth_bound_is_checked :: proc(t: ^testing.T) {
	testing.expect(t, depth_ok(MAX_DEPTH).ok)
	d := depth_ok(MAX_DEPTH + 1)
	testing.expect(t, !d.ok && d.reason == .Bad_Depth)
}
