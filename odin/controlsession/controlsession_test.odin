#+test
package controlsession

import "core:testing"

@(private = "file")
fresh :: proc(t: ^testing.T, op: Operation = .Resume) -> (c: Control) {
	testing.expect(t, cs_init(&c, op, 7, 12))
	return
}

@(test)
init_rejects_invalid_bindings_without_change :: proc(t: ^testing.T) {
	c: Control
	testing.expect(t, !cs_init(&c, .None, 1, 1))
	testing.expect(t, !cs_init(&c, Operation(9), 1, 1))
	testing.expect(t, !cs_init(&c, .Cancel, 0, 1))
	testing.expect(t, !cs_init(&c, .Cancel, 1, 0))
	testing.expect(t, !cs_init(&c, .Cancel, 1, 0x1_0000_0000))
	testing.expect_value(t, c, Control{})
	testing.expect(t, cs_init(&c, .Cancel, 1, 0xffff_ffff))
	testing.expect(t, cs_invariant(&c))
}

@(test)
happy_path_counts_stay_ordered :: proc(t: ^testing.T) {
	c := fresh(t)
	testing.expect(t, cs_reserve(&c, 7) && cs_invariant(&c))
	testing.expect(t, cs_dispatch(&c, 7) && cs_invariant(&c))
	testing.expect(t, cs_admit(&c, 7, .Resume, 12, true) && cs_invariant(&c))
	testing.expect(t, cs_settle(&c, 7, true) && cs_invariant(&c))
	testing.expect(t, cs_reply(&c, 7) && cs_invariant(&c))
	testing.expect_value(t, c.replies, u8(1))
}

@(test)
every_repeat_and_skip_is_refused_without_change :: proc(t: ^testing.T) {
	c := fresh(t)
	before := c
	testing.expect(t, !cs_dispatch(&c, 7), "dispatch needs a reservation")
	testing.expect(t, !cs_admit(&c, 7, .Resume, 12, true), "admission needs a dispatch")
	testing.expect(t, !cs_settle(&c, 7, true), "settlement needs a dispatch")
	testing.expect(t, !cs_reply(&c, 7), "reply needs a settlement")
	testing.expect_value(t, c, before)
	testing.expect(t, cs_reserve(&c, 7))
	before = c
	testing.expect(t, !cs_reserve(&c, 7), "second attempt")
	testing.expect_value(t, c, before)
	testing.expect(t, cs_dispatch(&c, 7))
	before = c
	testing.expect(t, !cs_dispatch(&c, 7), "duplicate dispatch")
	testing.expect_value(t, c, before)
	testing.expect(t, cs_admit(&c, 7, .Resume, 12, true))
	before = c
	testing.expect(t, !cs_admit(&c, 7, .Resume, 12, true), "duplicate admission")
	testing.expect_value(t, c, before)
}

@(test)
admission_needs_exact_scope_revision_owner_and_generation :: proc(t: ^testing.T) {
	cases := []struct {
		gen:   u64,
		op:    Operation,
		rev:   u64,
		exact: bool,
	}{{8, .Resume, 12, true}, {0, .Resume, 12, true}, {7, .Cancel, 12, true}, {7, .Continue, 12, true}, {7, .None, 12, true}, {7, .Resume, 11, true}, {7, .Resume, 13, true}, {7, .Resume, 12, false}}
	for tc in cases {
		c := fresh(t)
		testing.expect(t, cs_reserve(&c, 7) && cs_dispatch(&c, 7))
		before := c
		testing.expect(t, !cs_admit(&c, tc.gen, tc.op, tc.rev, tc.exact))
		testing.expect_value(t, c, before)
	}
}

@(test)
retirement_is_monotone_and_suppresses_late_success :: proc(t: ^testing.T) {
	c := fresh(t)
	testing.expect(t, cs_reserve(&c, 7) && cs_dispatch(&c, 7) && cs_admit(&c, 7, .Resume, 12, true))
	testing.expect(t, cs_retire(&c))
	testing.expect(t, !cs_retire(&c), "retire is not repeatable")
	// Outstanding cleanup may still settle, but no success is handed off.
	testing.expect(t, cs_settle(&c, 7, true) && cs_invariant(&c))
	testing.expect(t, !cs_reply(&c, 7))
	testing.expect_value(t, c.replies, u8(0))
	testing.expect(t, !cs_can_rearm(&c))
}

@(test)
retired_generation_cannot_reserve_dispatch_or_admit :: proc(t: ^testing.T) {
	c := fresh(t)
	testing.expect(t, cs_retire(&c))
	before := c
	testing.expect(t, !cs_reserve(&c, 7))
	testing.expect(t, !cs_dispatch(&c, 7))
	testing.expect(t, !cs_admit(&c, 7, .Resume, 12, true))
	testing.expect_value(t, c, before)
	d := fresh(t)
	testing.expect(t, cs_reserve(&d, 7) && cs_dispatch(&d, 7) && cs_retire(&d))
	testing.expect(t, !cs_admit(&d, 7, .Resume, 12, true), "retired before owner admission")
}

@(test)
refusal_before_admission_closes_without_a_settlement :: proc(t: ^testing.T) {
	c := fresh(t)
	testing.expect(t, cs_reserve(&c, 7) && cs_dispatch(&c, 7))
	testing.expect(t, !cs_settle(&c, 7, true), "no confirmed settlement without admission")
	testing.expect(t, cs_settle(&c, 7, false) && cs_invariant(&c))
	testing.expect(t, !cs_settle(&c, 7, false), "closed once")
	testing.expect(t, !cs_reply(&c, 7))
	testing.expect_value(t, c.settlements, u8(0))
}

@(test)
a_lost_delivery_never_rearms :: proc(t: ^testing.T) {
	c := fresh(t)
	testing.expect(t, cs_can_rearm(&c))
	testing.expect(t, cs_reserve(&c, 7) && cs_dispatch(&c, 7) && cs_admit(&c, 7, .Resume, 12, true))
	testing.expect(t, cs_settle(&c, 7, true) && cs_reply(&c, 7))
	// The transport failed after the reply decision. Nothing restores a right.
	testing.expect(t, !cs_can_rearm(&c))
	testing.expect(t, !cs_reserve(&c, 7))
	testing.expect(t, !cs_dispatch(&c, 7))
}

@(test)
slot_has_fixed_length_for_every_decimal_width :: proc(t: ^testing.T) {
	values := []u64{1, 9, 10, 99, 4096, 99999, 999999999, 1000000000, 0xffff_ffff}
	for v in values {
		slot: [MAX_REVISION_DIGITS + 2]u8
		testing.expect(t, cs_fill_slot(slot[:], v))
		testing.expect_value(t, slot[0], u8('"'))
		end := 1
		for slot[end] != '"' { end += 1 }
		digits := string(slot[1:end])
		x: u64
		for ch in transmute([]u8)digits { x = x * 10 + u64(ch - '0') }
		testing.expect_value(t, x, v)
		testing.expect(t, end == 1 || digits[0] != '0')
		for k in end + 1 ..< len(slot) { testing.expect_value(t, slot[k], u8(' ')) }
	}
	short: [MAX_REVISION_DIGITS + 1]u8
	testing.expect(t, !cs_fill_slot(short[:], 1), "one byte short")
	long: [MAX_REVISION_DIGITS + 3]u8
	testing.expect(t, !cs_fill_slot(long[:], 1), "one byte long")
	exact: [MAX_REVISION_DIGITS + 2]u8
	testing.expect(t, !cs_fill_slot(exact[:], 0x1_0000_0000), "above u32")
}

@(test)
a_finished_head_replaces_the_dispatch_only_for_resume :: proc(t: ^testing.T) {
	c := fresh(t)
	testing.expect(t, !cs_observe_terminal(&c, 7, 12, true), "observation needs a reservation")
	testing.expect(t, cs_reserve(&c, 7))
	before := c
	testing.expect(t, !cs_observe_terminal(&c, 8, 12, true))
	testing.expect(t, !cs_observe_terminal(&c, 7, 11, true))
	testing.expect(t, !cs_observe_terminal(&c, 7, 12, false))
	testing.expect_value(t, c, before)
	testing.expect(t, cs_observe_terminal(&c, 7, 12, true) && cs_invariant(&c))
	testing.expect(t, !cs_observe_terminal(&c, 7, 12, true), "observed once")
	testing.expect(t, !cs_dispatch(&c, 7), "no write after an observation")
	testing.expect(t, cs_reply(&c, 7) && cs_invariant(&c))
	testing.expect(t, !cs_reply(&c, 7))
	for op in ([]Operation{.Cancel, .Continue, .Rerun}) {
		d := fresh(t, op)
		testing.expect(t, cs_reserve(&d, 7))
		testing.expect(t, !cs_observe_terminal(&d, 7, 12, true))
	}
	late := fresh(t)
	testing.expect(t, cs_reserve(&late, 7) && cs_observe_terminal(&late, 7, 12, true) && cs_retire(&late))
	testing.expect(t, !cs_reply(&late, 7), "late success")
}

// Exhaustive reachability over every transition: the count order always holds.
@(test)
exhaustive_walk_preserves_the_invariant :: proc(t: ^testing.T) {
	Step :: enum u8 {
		Reserve,
		Dispatch,
		Admit_Ok,
		Admit_Bad_Revision,
		Settle_Ok,
		Settle_Refused,
		Reply,
		Retire,
		Observe,
		Observe_Stale,
	}
	visited := 0
	walk :: proc(t: ^testing.T, start: Control, depth: int, visited: ^int) {
		c := start
		testing.expect(t, cs_invariant(&c))
		visited^ += 1
		if depth == 0 { return }
		for s in Step {
			n := c
			ok: bool
			switch s {
			case .Reserve: ok = cs_reserve(&n, 7)
			case .Dispatch: ok = cs_dispatch(&n, 7)
			case .Admit_Ok: ok = cs_admit(&n, 7, .Resume, 12, true)
			case .Admit_Bad_Revision: ok = cs_admit(&n, 7, .Resume, 13, true)
			case .Settle_Ok: ok = cs_settle(&n, 7, true)
			case .Settle_Refused: ok = cs_settle(&n, 7, false)
			case .Reply: ok = cs_reply(&n, 7)
			case .Retire: ok = cs_retire(&n)
			case .Observe: ok = cs_observe_terminal(&n, 7, 12, true)
			case .Observe_Stale: ok = cs_observe_terminal(&n, 7, 13, true)
			}
			if !ok { testing.expect_value(t, n, c) }
			if s == .Admit_Bad_Revision || s == .Observe_Stale { testing.expect(t, !ok) }
			walk(t, n, depth - 1, visited)
		}
	}
	c := fresh(t)
	walk(t, c, 6, &visited)
	testing.expect(t, visited > 1000)
}
