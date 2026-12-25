#+test
package flowcore

import "core:testing"

@(private = "file")
LIMIT :: 40

@(private = "file")
Job :: struct {
	t:    Ticket,
	slot: u32,
}

@(private = "file")
begin :: proc(t: ^testing.T, w: ^Window, used: ^u32, n, c: u32) {
	used^ += 1
	testing.expect_value(t, window_open(w, 7, used^, 5, 6, n, c, used^, LIMIT), Window_Open.Opened)
	testing.expect(t, window_invariant(w), "invariant after open")
}

@(private = "file")
launch :: proc(t: ^testing.T, w: ^Window, used: ^u32) -> Job {
	tk, slot, r := window_issue(w, used, LIMIT)
	testing.expect_value(t, r, Window_Issue.Issued)
	testing.expect_value(t, window_start(w, slot, tk), Window_Start.Authorized)
	testing.expect(t, window_invariant(w), "invariant after issue and start")
	return Job{tk, slot}
}

@(private = "file")
commit :: proc(t: ^testing.T, w: ^Window, j: Job) {
	testing.expect_value(t, window_settle(w, j.slot, j.t, true, 5), Window_Settle.Committed)
	testing.expect(t, window_invariant(w), "invariant after commit")
}

@(test)
invariant_holds_after_failure_and_drain :: proc(t: ^testing.T) {
	w: Window
	used: u32
	begin(t, &w, &used, 6, 2)
	a := launch(t, &w, &used)
	b := launch(t, &w, &used)
	testing.expect_value(t, window_settle(&w, a.slot, a.t, false, 0), Window_Settle.Failed)
	testing.expect(t, window_invariant(&w), "invariant after failure")
	testing.expect_value(t, w.dropped, u32(1))
	testing.expect_value(t, w.live, u32(1))
	testing.expect(t, !window_drained(&w), "one job still live")
	testing.expect_value(t, window_settle(&w, b.slot, b.t, true, 5), Window_Settle.Drained)
	testing.expect(t, window_invariant(&w), "invariant after drain")
	testing.expect_value(t, w.dropped, u32(2))
	testing.expect_value(t, w.done, u32(0))
	testing.expect(t, window_drained(&w), "drained")
	// A stale return after the drain changes nothing.
	testing.expect_value(t, window_settle(&w, b.slot, b.t, true, 5), Window_Settle.Ignored)
	testing.expect(t, window_invariant(&w), "invariant after stale return")
	testing.expect_value(t, w.dropped, u32(2))
	testing.expect(t, window_close(&w), "close after drain")
	testing.expect(t, window_invariant(&w), "invariant after close")
}

@(test)
invariant_holds_after_stop_with_commits_and_live :: proc(t: ^testing.T) {
	w: Window
	used: u32
	begin(t, &w, &used, 5, 2)
	a := launch(t, &w, &used)
	b := launch(t, &w, &used)
	commit(t, &w, a)
	c := launch(t, &w, &used)
	window_stop(&w, .Cancelled)
	testing.expect(t, window_invariant(&w), "invariant after stop")
	testing.expect_value(t, w.done, u32(1))
	testing.expect_value(t, w.live, u32(2))
	testing.expect_value(t, w.dropped, u32(0))
	_, _, r := window_issue(&w, &used, LIMIT)
	testing.expect_value(t, r, Window_Issue.Stopped)
	testing.expect_value(t, window_settle(&w, b.slot, b.t, true, 5), Window_Settle.Drained)
	testing.expect(t, window_invariant(&w), "invariant after first drain")
	testing.expect_value(t, window_settle(&w, c.slot, c.t, true, 5), Window_Settle.Drained)
	testing.expect(t, window_invariant(&w), "invariant after second drain")
	testing.expect_value(t, w.done + w.live + w.dropped, w.next)
	testing.expect_value(t, w.dropped, u32(2))
}

@(test)
invariant_holds_after_refused_start :: proc(t: ^testing.T) {
	w: Window
	used: u32
	begin(t, &w, &used, 3, 2)
	tk, slot, r := window_issue(&w, &used, LIMIT)
	testing.expect_value(t, r, Window_Issue.Issued)
	testing.expect(t, window_invariant(&w), "invariant after issue")
	window_start_refused(&w, slot, tk, .Out_Of_Memory)
	testing.expect(t, window_invariant(&w), "invariant after refusal")
	testing.expect_value(t, w.dropped, u32(1))
	testing.expect_value(t, w.live, u32(0))
	testing.expect_value(t, w.phase, Window_Phase.Stopped)
	// A repeated refusal frees nothing more.
	window_start_refused(&w, slot, tk, .Out_Of_Memory)
	testing.expect(t, window_invariant(&w), "invariant after repeated refusal")
	testing.expect_value(t, w.dropped, u32(1))
}

@(test)
invariant_holds_after_limit_stop :: proc(t: ^testing.T) {
	w: Window
	used: u32
	begin(t, &w, &used, 3, 1)
	a := launch(t, &w, &used)
	testing.expect_value(t, window_settle(&w, a.slot, a.t, true, WINDOW_MAX_RESULT_BYTES), Window_Settle.Limit)
	testing.expect(t, window_invariant(&w), "invariant after limit")
	testing.expect_value(t, w.dropped, u32(1))
}

@(test)
invariant_holds_after_stop_following_join_claim :: proc(t: ^testing.T) {
	w: Window
	used: u32
	begin(t, &w, &used, 2, 2)
	a := launch(t, &w, &used)
	b := launch(t, &w, &used)
	commit(t, &w, a)
	commit(t, &w, b)
	jt, jr := window_claim_join(&w, &used, LIMIT)
	testing.expect_value(t, jr, Window_Join.Claimed)
	testing.expect_value(t, jt.step, u32(6))
	testing.expect(t, window_invariant(&w), "invariant after claim")
	window_stop(&w, .Cancelled)
	testing.expect(t, window_invariant(&w), "invariant after post-claim stop")
	testing.expect(t, w.joined && w.phase == .Stopped, "claim stays consumed")
	testing.expect_value(t, w.dropped, u32(0))
	testing.expect(t, !window_join_ready(&w), "no second claim")
	_, again := window_claim_join(&w, &used, LIMIT)
	testing.expect_value(t, again, Window_Join.Not_Ready)
	testing.expect(t, window_invariant(&w), "invariant after refused second claim")
	testing.expect(t, window_close(&w), "close")
	testing.expect(t, window_invariant(&w), "invariant after close")
}

@(test)
invariant_holds_through_empty_window :: proc(t: ^testing.T) {
	w: Window
	used: u32
	begin(t, &w, &used, 0, 1)
	_, r := window_claim_join(&w, &used, LIMIT)
	testing.expect_value(t, r, Window_Join.Claimed)
	testing.expect(t, window_invariant(&w), "invariant after empty claim")
	window_stop(&w, .Timeout)
	testing.expect(t, window_invariant(&w), "invariant after empty stop")
}

@(test)
invariant_rejects_invalid_snapshots :: proc(t: ^testing.T) {
	good: Window
	used: u32
	begin(t, &good, &used, 4, 2)
	a := launch(t, &good, &used)
	b := launch(t, &good, &used)
	commit(t, &good, a)
	testing.expect(t, !window_invariant(nil), "nil")

	w := good
	w.done += 1
	testing.expect(t, !window_invariant(&w), "done over count")

	w = good
	w.dropped = 1
	testing.expect(t, !window_invariant(&w), "running with a dropped index")

	w = good
	w.stop = .Failed
	testing.expect(t, !window_invariant(&w), "running with a stop cause")

	w = good
	w.phase = .Stopped
	testing.expect(t, !window_invariant(&w), "stopped without a cause")

	w = good
	w.joined = true
	testing.expect(t, !window_invariant(&w), "joined before all done")

	w = good
	w.spent += 1
	testing.expect(t, !window_invariant(&w), "spent differs from issued")

	w = good
	w.committed[0] |= 1 << 3
	testing.expect(t, !window_invariant(&w), "commit bit beyond next")

	w = good
	w.committed[0] &~= 1
	testing.expect(t, !window_invariant(&w), "commit bit missing for done")

	w = good
	w.slots[b.slot].ticket.item = 0
	testing.expect(t, !window_invariant(&w), "live slot on a committed index")

	w = good
	w.slots[1 - b.slot] = w.slots[b.slot]
	w.live += 1
	w.next += 1
	testing.expect(t, !window_invariant(&w), "duplicate live item")

	w = good
	w.bytes = WINDOW_MAX_RESULT_BYTES + 1
	testing.expect(t, !window_invariant(&w), "bytes over ceiling")

	// A stopped snapshot with a hidden loss is rejected too.
	window_stop(&good, .Cancelled)
	testing.expect(t, window_invariant(&good), "stopped snapshot valid")
	good.dropped += 1
	testing.expect(t, !window_invariant(&good), "dropped without a freed slot")
}
