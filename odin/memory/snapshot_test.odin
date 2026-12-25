#+test
package memory

import "core:testing"

@(private)
entry :: proc(key: string, version: u64, state: State, value: string) -> Entry {
	r := Revision{version = version, parent = version - 1, state = state}
	if state == .Live {
		r.digest = digest_of(transmute([]u8)value)
	}
	e, _ := make_entry(key, r)
	return e
}

@(private)
no_receipt :: Snap_Receipt{}

@(test)
fresh_capture_requires_the_expected_epoch :: proc(t: ^testing.T) {
	r := Snap_Request{verb = .Capture, id = "s1", expected = 3, expires = 100}
	testing.expect_value(t, decide_snapshot(r, 3, no_receipt, false), Snap_Outcome.Apply)
	testing.expect_value(t, decide_snapshot(r, 4, no_receipt, false), Snap_Outcome.Conflict)
	testing.expect_value(t, decide_snapshot(r, 2, no_receipt, false), Snap_Outcome.Conflict)
}

@(test)
stale_restore_conflicts :: proc(t: ^testing.T) {
	r := Snap_Request{verb = .Restore, id = "s1", expected = 3}
	testing.expect_value(t, decide_snapshot(r, 3, no_receipt, true), Snap_Outcome.Apply)
	testing.expect_value(t, decide_snapshot(r, 4, no_receipt, true), Snap_Outcome.Conflict)
}

@(test)
used_capture_id_conflicts :: proc(t: ^testing.T) {
	r := Snap_Request{verb = .Capture, id = "s1", expected = 3, expires = 100}
	testing.expect_value(t, decide_snapshot(r, 3, no_receipt, true), Snap_Outcome.Conflict)
}

@(test)
exact_retry_replays_after_the_epoch_advanced :: proc(t: ^testing.T) {
	r := Snap_Request{verb = .Restore, id = "s1", expected = 3}
	c := Snap_Receipt{found = true, verb = .Restore, id = "s1", expected = 3}
	testing.expect_value(t, decide_snapshot(r, 9, c, true), Snap_Outcome.Replay)
	cap := Snap_Request{verb = .Capture, id = "s1", expected = 3, expires = 100}
	cc := Snap_Receipt{found = true, verb = .Capture, id = "s1", expected = 3, expires = 100}
	testing.expect_value(t, decide_snapshot(cap, 9, cc, true), Snap_Outcome.Replay)
}

@(test)
changed_delivery_tuple_conflicts :: proc(t: ^testing.T) {
	cc := Snap_Receipt{found = true, verb = .Capture, id = "s1", expected = 3, expires = 100}
	for r in ([]Snap_Request {
			{verb = .Capture, id = "s2", expected = 3, expires = 100},
			{verb = .Capture, id = "s1", expected = 4, expires = 100},
			{verb = .Capture, id = "s1", expected = 3, expires = 101},
			{verb = .Restore, id = "s1", expected = 3},
		}) {
		testing.expect_value(t, decide_snapshot(r, 3, cc, true), Snap_Outcome.Conflict)
	}
}

@(test)
restore_at_the_epoch_maximum_overflows :: proc(t: ^testing.T) {
	r := Snap_Request{verb = .Restore, id = "s1", expected = MAX_EPOCH}
	testing.expect_value(t, decide_snapshot(r, MAX_EPOCH, no_receipt, true), Snap_Outcome.Overflow)
	_, ok := next_epoch(MAX_EPOCH)
	testing.expect(t, !ok)
	v, ok2 := next_epoch(MAX_EPOCH - 1)
	testing.expect(t, ok2)
	testing.expect_value(t, v, MAX_EPOCH)
}

@(test)
next_epoch_is_strictly_greater :: proc(t: ^testing.T) {
	for e in ([]u64{0, 1, 41, 1 << 40}) {
		v, ok := next_epoch(e)
		testing.expect(t, ok)
		testing.expect_value(t, v, e + 1)
	}
}

@(test)
expiry_is_exclusive :: proc(t: ^testing.T) {
	testing.expect(t, active(99, 100))
	testing.expect(t, !active(100, 100))
	testing.expect(t, !active(101, 100))
}

@(test)
capture_lifetime_is_bounded :: proc(t: ^testing.T) {
	testing.expect(t, valid_expiry(10, 11))
	testing.expect(t, valid_expiry(10, 10 + MAX_TTL))
	testing.expect(t, !valid_expiry(10, 10))
	testing.expect(t, !valid_expiry(10, 9))
	testing.expect(t, !valid_expiry(10, 11 + MAX_TTL))
	testing.expect(t, !valid_expiry(MAX_EPOCH, MAX_EPOCH))
}

@(test)
restore_walks_the_sorted_union :: proc(t: ^testing.T) {
	captured := []Entry{entry("a", 1, .Live, "alpha"), entry("c", 2, .Deleted, ""), entry("d", 1, .Live, "same")}
	current := []Entry{entry("a", 3, .Live, "beta"), entry("b", 1, .Live, "extra"), entry("c", 2, .Deleted, ""), entry("d", 1, .Live, "same"), entry("e", 2, .Deleted, "")}
	out: [16]Step
	n, ok := plan_restore(captured, current, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, entry_key(&out[0].entry), "a")
	testing.expect_value(t, out[0].verb, Verb.Update)
	testing.expect_value(t, out[0].entry.version, u64(3))
	testing.expect_value(t, out[0].entry.digest, digest_of(transmute([]u8)string("alpha")))
	testing.expect_value(t, entry_key(&out[1].entry), "b")
	testing.expect_value(t, out[1].verb, Verb.Delete)
	testing.expect_value(t, out[1].entry.version, u64(1))
}

@(test)
restore_recreates_deleted_and_absent_keys :: proc(t: ^testing.T) {
	captured := []Entry{entry("a", 1, .Live, "alpha"), entry("b", 1, .Live, "")}
	current := []Entry{entry("a", 2, .Deleted, "")}
	out: [4]Step
	n, ok := plan_restore(captured, current, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, n, 2)
	testing.expect_value(t, out[0].verb, Verb.Put)
	testing.expect_value(t, out[0].entry.version, u64(2))
	testing.expect_value(t, out[1].verb, Verb.Put)
	testing.expect_value(t, out[1].entry.version, u64(0))
	// Empty live bytes are live.
	testing.expect_value(t, out[1].entry.digest, digest_of(nil))
}

@(test)
restore_without_changes_is_empty :: proc(t: ^testing.T) {
	same := []Entry{entry("a", 1, .Live, "alpha"), entry("b", 2, .Deleted, "")}
	out: [4]Step
	n, ok := plan_restore(same, same, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, n, 0)
	n, ok = plan_restore(nil, nil, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, n, 0)
}

@(test)
restore_deletes_a_live_key_absent_from_an_empty_capture :: proc(t: ^testing.T) {
	current := []Entry{entry("a", 1, .Live, "alpha")}
	out: [4]Step
	n, ok := plan_restore(nil, current, out[:])
	testing.expect(t, ok)
	testing.expect_value(t, n, 1)
	testing.expect_value(t, out[0].verb, Verb.Delete)
}

@(test)
restore_rejects_unsorted_or_short_buffers :: proc(t: ^testing.T) {
	bad := []Entry{entry("b", 1, .Live, "x"), entry("a", 1, .Live, "y")}
	out: [4]Step
	_, ok := plan_restore(bad, nil, out[:])
	testing.expect(t, !ok)
	dup := []Entry{entry("a", 1, .Live, "x"), entry("a", 2, .Live, "y")}
	_, ok = plan_restore(dup, nil, out[:])
	testing.expect(t, !ok)
	one: [1]Step
	_, ok = plan_restore(bad[:1], bad[:1], one[:])
	testing.expect(t, !ok)
}

@(test)
manifest_binds_every_projected_field :: proc(t: ^testing.T) {
	es := []Entry{entry("a", 1, .Live, "alpha"), entry("b", 2, .Deleted, "")}
	base := manifest_digest("s", "i", 3, 100, es)
	testing.expect_value(t, manifest_digest("s", "i", 3, 100, es), base)
	testing.expect(t, manifest_digest("t", "i", 3, 100, es) != base)
	testing.expect(t, manifest_digest("s", "j", 3, 100, es) != base)
	testing.expect(t, manifest_digest("s", "i", 4, 100, es) != base)
	testing.expect(t, manifest_digest("s", "i", 3, 101, es) != base)
	testing.expect(t, manifest_digest("s", "i", 3, 100, es[:1]) != base)
	other := []Entry{entry("a", 1, .Live, "alphb"), es[1]}
	testing.expect(t, manifest_digest("s", "i", 3, 100, other) != base)
	moved := []Entry{entry("a", 2, .Live, "alpha"), es[1]}
	testing.expect(t, manifest_digest("s", "i", 3, 100, moved) != base)
	// Length prefixes keep field boundaries apart.
	testing.expect(t, manifest_digest("ab", "c", 3, 100, nil) != manifest_digest("a", "bc", 3, 100, nil))
}

@(test)
child_delivery_is_injective_bounded_and_outside_public_names :: proc(t: ^testing.T) {
	buf: [44]u8
	s := child_delivery(&buf, 7, 0)
	testing.expect_value(t, s, ".r7.0")
	testing.expect(t, !valid_name(s))
	r, i, ok := parse_child_delivery(s)
	testing.expect(t, ok)
	testing.expect_value(t, r, u64(7))
	testing.expect_value(t, i, u64(0))
	big := child_delivery(&buf, max(u64), max(u64))
	testing.expect_value(t, len(big), 43)
	r, i, ok = parse_child_delivery(big)
	testing.expect(t, ok)
	testing.expect_value(t, r, max(u64))
	testing.expect_value(t, i, max(u64))
	for bad in ([]string{"", ".r", ".r1", ".r1.", ".r01.0", ".r1.00", ".r0.1", "r1.0", ".r1.0x", ".r.1", ".r1.2.3", ".r99999999999999999999.0"}) {
		_, _, ok = parse_child_delivery(bad)
		testing.expect(t, !ok)
	}
	a := child_delivery(&buf, 1, 23)
	_, _, ok = parse_child_delivery(a)
	testing.expect(t, ok)
	b: [44]u8
	c := child_delivery(&b, 12, 3)
	testing.expect(t, a != c)
}
