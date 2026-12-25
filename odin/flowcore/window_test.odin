#+test
package flowcore

import "core:testing"

@(private = "file")
Slotted :: struct {
	t:    Ticket,
	slot: u32,
}

@(private = "file")
open_window :: proc(w: ^Window, n, c: u32, used: ^u32, limit: u32) -> Window_Open {
	used^ += 1 // the source step
	return window_open(w, 7, used^, 5, 6, n, c, used^, limit)
}

@(private = "file")
issue_start :: proc(t: ^testing.T, w: ^Window, used: ^u32, limit: u32) -> (s: Slotted, ok: bool) {
	tk, slot, r := window_issue(w, used, limit)
	if r != .Issued { return {}, false }
	testing.expect_value(t, window_start(w, slot, tk), Window_Start.Authorized)
	testing.expect(t, window_invariant(w), "invariant after issue")
	return Slotted{tk, slot}, true
}

@(test)
window_room_counts_source_workers_and_join :: proc(t: ^testing.T) {
	testing.expect(t, window_room(0, 256, 17) == true && window_room(0, 19, 17), "17 items need 19")
	testing.expect(t, !window_room(0, 18, 17), "one short")
	testing.expect(t, window_room(0, 2, 0) && !window_room(0, 1, 0), "empty needs two")
	testing.expect(t, window_room(2, 21, 17) && !window_room(2, 20, 17), "prior steps stay charged")
	testing.expect(t, !window_room(3, 2, 0), "used over limit")
	testing.expect(t, window_room(0, 1000, 254) && !window_room(0, 1000, 255), "255 never fits")
	testing.expect(t, !window_room(1, 1000, 254), "budget caps at 256")
}

@(test)
window_refills_before_the_slowest_sibling_settles :: proc(t: ^testing.T) {
	w: Window
	used: u32
	testing.expect_value(t, open_window(&w, 17, 2, &used, 40), Window_Open.Opened)
	a, _ := issue_start(t, &w, &used, 40)
	b, _ := issue_start(t, &w, &used, 40)
	testing.expect_value(t, a.t.item, u32(0))
	testing.expect_value(t, b.t.item, u32(1))
	_, _, full := window_issue(&w, &used, 40)
	testing.expect_value(t, full, Window_Issue.Full)
	// Item 1 returns while item 0 stays blocked. Refill repeats.
	blocked := a
	cur := b
	peak := w.live
	for want in u32(2) ..< 17 {
		testing.expect_value(t, window_settle(&w, cur.slot, cur.t, true, 5), Window_Settle.Committed)
		n, ok := issue_start(t, &w, &used, 40)
		testing.expect(t, ok, "refill without waiting")
		testing.expect_value(t, n.t.item, want)
		testing.expect(t, w.live <= 2, "capacity")
		peak = max(peak, w.live)
		cur = n
		testing.expect(t, w.slots[blocked.slot].busy, "item 0 still live")
	}
	testing.expect_value(t, peak, u32(2))
	testing.expect(t, !window_join_ready(&w), "not ready while live")
	testing.expect_value(t, window_settle(&w, cur.slot, cur.t, true, 5), Window_Settle.Committed)
	testing.expect_value(t, window_settle(&w, blocked.slot, blocked.t, true, 5), Window_Settle.Committed)
	_, _, ex := window_issue(&w, &used, 40)
	testing.expect_value(t, ex, Window_Issue.Exhausted)
	testing.expect(t, window_join_ready(&w), "join ready")
	jt, jr := window_claim_join(&w, &used, 40)
	testing.expect_value(t, jr, Window_Join.Claimed)
	testing.expect_value(t, jt.step, u32(6))
	testing.expect_value(t, used, u32(19))
	_, again := window_claim_join(&w, &used, 40)
	testing.expect_value(t, again, Window_Join.Not_Ready)
	testing.expect_value(t, used, u32(19))
	for i in u32(0) ..< 17 { testing.expect(t, window_committed(&w, i), "all covered") }
	testing.expect(t, window_close(&w), "close")
	testing.expect_value(t, w.phase, Window_Phase.Closed)
}

@(test)
window_empty_has_zero_workers_and_one_join :: proc(t: ^testing.T) {
	w: Window
	used: u32
	testing.expect_value(t, open_window(&w, 0, 1, &used, 2), Window_Open.Opened)
	_, _, r := window_issue(&w, &used, 2)
	testing.expect_value(t, r, Window_Issue.Exhausted)
	jt, jr := window_claim_join(&w, &used, 2)
	testing.expect_value(t, jr, Window_Join.Claimed)
	testing.expect_value(t, jt.serial, u32(2))
	_, again := window_claim_join(&w, &used, 2)
	testing.expect_value(t, again, Window_Join.Not_Ready)
	testing.expect_value(t, w.bytes, u32(2))
}

@(test)
window_open_fails_on_shortage_without_state :: proc(t: ^testing.T) {
	w: Window
	used: u32 = 1
	testing.expect_value(t, window_open(&w, 7, 1, 5, 6, 17, 2, used, 18), Window_Open.Step_Limit)
	testing.expect_value(t, w.phase, Window_Phase.Idle)
	testing.expect_value(t, window_open(&w, 0, 1, 5, 6, 1, 2, used, 18), Window_Open.Invalid)
	testing.expect_value(t, window_open(&w, 7, 1, 5, 6, 255, 2, used, 256), Window_Open.Invalid)
	testing.expect_value(t, window_open(&w, 7, 1, 5, 6, 1, 3, used, 256), Window_Open.Invalid)
	testing.expect_value(t, window_open(&w, 7, 1, 5, 6, 1, 0, used, 256), Window_Open.Invalid)
	testing.expect_value(t, window_open(&w, 7, 2, 5, 6, 1, 1, used, 256), Window_Open.Invalid)
}

@(test)
window_rejects_duplicate_start_and_stale_receipts :: proc(t: ^testing.T) {
	w: Window
	used: u32
	_ = open_window(&w, 4, 2, &used, 20)
	a, _ := issue_start(t, &w, &used, 20)
	before := used
	testing.expect_value(t, window_start(&w, a.slot, a.t), Window_Start.Duplicate)
	testing.expect_value(t, used, before)
	testing.expect_value(t, window_start(&w, 1, a.t), Window_Start.Unknown)
	// Each wrong field is ignored and changes nothing.
	for i in 0 ..< 6 {
		f := a.t
		slot := a.slot
		switch i {
		case 0: f.run_id += 1
		case 1: f.serial += 1
		case 2: f.step += 1
		case 3: f.wave += 1
		case 4: f.item += 1
		case 5: slot = 1
		}
		testing.expect_value(t, window_settle(&w, slot, f, true, 3), Window_Settle.Ignored)
	}
	testing.expect_value(t, w.done, u32(0))
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, 3), Window_Settle.Committed)
	// Repeated and post reuse receipts cannot commit again.
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, 3), Window_Settle.Ignored)
	b, _ := issue_start(t, &w, &used, 20)
	testing.expect_value(t, b.slot, a.slot)
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, 3), Window_Settle.Ignored)
	testing.expect_value(t, w.done, u32(1))
	testing.expect(t, window_invariant(&w), "invariant")
	// A settle before start authority is not accepted.
	tk, slot, r := window_issue(&w, &used, 20)
	testing.expect_value(t, r, Window_Issue.Issued)
	testing.expect_value(t, window_settle(&w, slot, tk, true, 3), Window_Settle.Ignored)
}

@(test)
window_failure_drains_and_never_joins :: proc(t: ^testing.T) {
	w: Window
	used: u32
	_ = open_window(&w, 5, 2, &used, 20)
	a, _ := issue_start(t, &w, &used, 20)
	b, _ := issue_start(t, &w, &used, 20)
	testing.expect_value(t, window_settle(&w, b.slot, b.t, false, 0), Window_Settle.Failed)
	testing.expect_value(t, w.stop, Window_Stop.Failed)
	_, _, r := window_issue(&w, &used, 20)
	testing.expect_value(t, r, Window_Issue.Stopped)
	testing.expect(t, !window_drained(&w), "sibling still live")
	testing.expect(t, !window_close(&w), "no close before drain")
	window_stop(&w, .Cancelled)
	testing.expect_value(t, w.stop, Window_Stop.Failed) // first claim wins
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, 3), Window_Settle.Drained)
	testing.expect_value(t, w.done, u32(0))
	testing.expect(t, window_drained(&w), "drained")
	_, jr := window_claim_join(&w, &used, 20)
	testing.expect_value(t, jr, Window_Join.Not_Ready)
	testing.expect(t, window_close(&w), "close after drain")
}

@(test)
window_cancel_racing_last_success_is_not_a_join :: proc(t: ^testing.T) {
	w: Window
	used: u32
	_ = open_window(&w, 1, 1, &used, 20)
	a, _ := issue_start(t, &w, &used, 20)
	window_stop(&w, .Cancelled)
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, 3), Window_Settle.Drained)
	testing.expect(t, !window_join_ready(&w), "no join after stop")
	_, _, r := window_issue(&w, &used, 20)
	testing.expect_value(t, r, Window_Issue.Stopped)
}

@(test)
window_refused_start_has_no_phantom_join :: proc(t: ^testing.T) {
	w: Window
	used: u32
	_ = open_window(&w, 2, 2, &used, 20)
	tk, slot, _ := window_issue(&w, &used, 20)
	window_start_refused(&w, slot, tk, .Internal)
	testing.expect_value(t, w.stop, Window_Stop.Internal)
	testing.expect(t, window_drained(&w), "slot released")
	testing.expect(t, !window_join_ready(&w), "no join")
}

@(test)
window_budget_bounds_every_debit :: proc(t: ^testing.T) {
	w: Window
	used: u32
	testing.expect_value(t, open_window(&w, 1, 1, &used, 3), Window_Open.Opened)
	a, _ := issue_start(t, &w, &used, 3)
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, 3), Window_Settle.Committed)
	_, jr := window_claim_join(&w, &used, 3)
	testing.expect_value(t, jr, Window_Join.Claimed)
	testing.expect_value(t, used, u32(3))
	// A lowered limit stops issue at the debit.
	w2: Window
	u2: u32
	_ = open_window(&w2, 2, 2, &u2, 10)
	_, _, r := window_issue(&w2, &u2, 1)
	testing.expect_value(t, r, Window_Issue.No_Credit)
	testing.expect_value(t, u2, u32(1))
}

@(test)
window_join_bytes_stop_at_the_exact_ceiling :: proc(t: ^testing.T) {
	// Two bytes plus n items plus n-1 commas must fit 196633.
	w: Window
	used: u32
	_ = open_window(&w, 2, 2, &used, 20)
	a, _ := issue_start(t, &w, &used, 20)
	b, _ := issue_start(t, &w, &used, 20)
	half: u32 = (WINDOW_MAX_RESULT_BYTES - 3) / 2
	testing.expect_value(t, window_settle(&w, b.slot, b.t, true, half), Window_Settle.Committed)
	rest := u32(WINDOW_MAX_RESULT_BYTES - 3) - half
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, rest + 1), Window_Settle.Limit)
	testing.expect_value(t, w.stop, Window_Stop.Limit)
	// Exact fit commits.
	w2: Window
	u2: u32
	_ = open_window(&w2, 2, 2, &u2, 20)
	c, _ := issue_start(t, &w2, &u2, 20)
	d, _ := issue_start(t, &w2, &u2, 20)
	testing.expect_value(t, window_settle(&w2, d.slot, d.t, true, half), Window_Settle.Committed)
	testing.expect_value(t, window_settle(&w2, c.slot, c.t, true, rest), Window_Settle.Committed)
	testing.expect_value(t, w2.bytes, u32(WINDOW_MAX_RESULT_BYTES))
	testing.expect(t, window_join_ready(&w2), "exact ceiling joins")
	// A huge value cannot wrap.
	w3: Window
	u3: u32
	_ = open_window(&w3, 1, 1, &u3, 20)
	e, _ := issue_start(t, &w3, &u3, 20)
	testing.expect_value(t, window_settle(&w3, e.slot, e.t, true, max(u32)), Window_Settle.Limit)
}

@(test)
window_stale_receipts_never_authorize_more_work :: proc(t: ^testing.T) {
	w: Window
	used: u32
	_ = open_window(&w, 6, 2, &used, 20)
	a, _ := issue_start(t, &w, &used, 20)
	b, _ := issue_start(t, &w, &used, 20)
	before := used
	// Forged and swapped receipts free nothing, so issue stays full.
	testing.expect_value(t, window_settle(&w, a.slot, b.t, true, 3), Window_Settle.Ignored)
	testing.expect_value(t, window_settle(&w, b.slot, a.t, true, 3), Window_Settle.Ignored)
	_, _, r := window_issue(&w, &used, 20)
	testing.expect_value(t, r, Window_Issue.Full)
	testing.expect_value(t, used, before)
	testing.expect_value(t, w.live, u32(2))
	// A running window refuses a second open and a close before the join.
	testing.expect_value(t, window_open(&w, 7, 1, 5, 6, 1, 1, used, 20), Window_Open.Invalid)
	testing.expect(t, !window_close(&w), "no close while running")
	// A failed receipt after a stop is drained and never changes the stop claim.
	window_stop(&w, .Cancelled)
	testing.expect_value(t, window_settle(&w, a.slot, a.t, false, 0), Window_Settle.Drained)
	testing.expect_value(t, w.stop, Window_Stop.Cancelled)
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, 3), Window_Settle.Ignored)
	testing.expect_value(t, window_settle(&w, b.slot, b.t, true, 3), Window_Settle.Drained)
	testing.expect_value(t, w.done, u32(0))
	testing.expect(t, window_close(&w), "close after drain")
}

@(test)
window_schedules_agree_for_254_items_in_any_completion_order :: proc(t: ^testing.T) {
	for mode in 0 ..< 3 {
		w: Window
		used: u32
		testing.expect_value(t, open_window(&w, 254, 2, &used, 256), Window_Open.Opened)
		live: [2]Slotted
		have: [2]bool
		seed: u32 = 12345
		for {
			for i in 0 ..< 2 {
				if !have[i] {
					if s, ok := issue_start(t, &w, &used, 256); ok {
						live[i] = s
						have[i] = true
					}
				}
			}
			if !have[0] && !have[1] { break }
			pick := 0
			switch mode {
			case 0: pick = have[0] ? 0 : 1
			case 1: pick = have[1] ? 1 : 0
			case 2:
				seed = seed * 1664525 + 1013904223
				pick = int((seed >> 16) & 1)
				if !have[pick] { pick = 1 - pick }
			}
			testing.expect_value(t, window_settle(&w, live[pick].slot, live[pick].t, true, 4), Window_Settle.Committed)
			have[pick] = false
			testing.expect(t, window_invariant(&w), "invariant")
			testing.expect(t, w.live <= 2, "capacity")
		}
		testing.expect_value(t, w.done, u32(254))
		testing.expect(t, window_join_ready(&w), "join")
		_, jr := window_claim_join(&w, &used, 256)
		testing.expect_value(t, jr, Window_Join.Claimed)
		testing.expect_value(t, used, u32(256))
		_, _, r := window_issue(&w, &used, 256)
		testing.expect_value(t, r, Window_Issue.Exhausted)
	}
}
