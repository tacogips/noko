package flowrun

// Runner binding of the window kernel (docs/migration/noko-fanout-window.md).
// It reuses the one Sched for serials, live tickets, terminal latch and the
// two physical job slots. A tagged source never opens a batch. Its operands
// come from a borrowed Window_Set and its results go to one owned buffer.
// Legacy `run` passes no set, so none of this code is reachable from it.

import "../flowcore"
import "core:mem"

// Run an admitted plan whose tagged sources are described by `set`. The set is
// checked against the plan before any effect. A nil set is an internal error.
run_windows :: proc(plan: ^Plan, set: ^Window_Set, cfg: Run_Config, host: Host, a: mem.Allocator) -> Run_Result {
	if set == nil {
		return Run_Result{code = .Internal, a = a}
	}
	return run_with(plan, set, cfg, host, a)
}

// Result storage for the largest window, taken before any dispatch.
@(private)
window_reserve :: proc(rn: ^Runner, set: ^Window_Set, a: mem.Allocator) -> bool {
	rn.wset = set
	widest: u32
	for row in set.rows {
		if row.present {
			widest = max(widest, row.n)
		}
	}
	if widest == 0 {
		return true
	}
	res, err := make([]u8, int(widest) * MAX_TEXT_BYTES, a)
	if err != nil {
		return false
	}
	rn.win_res = res
	return true
}

@(private)
window_free :: proc(rn: ^Runner, a: mem.Allocator) {
	if rn.win_res != nil {
		mem.zero_explicit(raw_data(rn.win_res), len(rn.win_res))
		delete(rn.win_res, a)
		rn.win_res = nil
	}
	rn.win = {}
}

@(private)
window_row :: proc(rn: ^Runner, step: u32) -> (Window_Row, bool) {
	if rn.wset == nil || step >= MAX_STEPS || !rn.wset.rows[step].present {
		return {}, false
	}
	return rn.wset.rows[step], true
}

// True for a worker ticket of the live window.
@(private)
window_owns :: proc(rn: ^Runner, t: Ticket) -> bool {
	w := &rn.win
	return rn.wset != nil && w.phase == .Running && t.run_id == w.run_id && t.wave == w.id && t.step == w.worker
}

@(private)
window_input :: proc(rn: ^Runner, t: Ticket) -> string {
	row := rn.wset.rows[rn.wave_src]
	if t.item >= row.n {
		return ""
	}
	span := rn.wset.items[row.first + t.item]
	return string(rn.wset.pool[span.off:][:span.len])
}

@(private)
window_halt :: proc(rn: ^Runner, cause: Window_Stop) {
	window_stop(&rn.win, cause)
}

// Before a tagged source is issued, the budget must fund source, workers and
// join. Checked on every visit. A shortage stops the run with step_limit.
@(private)
window_short :: proc(rn: ^Runner) -> bool {
	s := &rn.sched
	if rn.wset == nil || s.phase != .Running || s.has_wave || !s.has_ready || s.live_n != 0 {
		return false
	}
	row, tagged := window_row(rn, s.ready)
	if !tagged || window_room(s.used, s.limit, row.n) {
		return false
	}
	sched_stop(s, .Step_Limit)
	return true
}

// The tagged source succeeded. Record the wave before any child effect.
@(private)
window_settle_source :: proc(rn: ^Runner, c: Completion, row: Window_Row) -> bool {
	t := c.ticket
	s := &rn.sched
	switch window_open(&rn.win, rn.run_id, t.serial, row.worker, row.join, row.n, row.c, s.used, s.limit) {
	case .Opened:
	case .Invalid:
		sched_stop(s, .Internal)
		signal_stop(rn)
		return true
	case .Step_Limit:
		sched_stop(s, .Step_Limit)
		signal_stop(rn)
		return true
	}
	if plan_node_kind(rn.plan, t.step) == .Agent {
		usage_collect(rn.collector, rn.run_id, t, c.usage, c.recovery)
	}
	flowcore.sched_clear_live(s)
	s.has_ready = false
	rn.wave_src = t.step
	rn.win_len = {}
	return true
}

// A valid worker success for the live window. Failure never reaches here.
@(private)
window_settle_worker :: proc(rn: ^Runner, c: Completion) -> bool {
	t := c.ticket
	slot, found := window_slot_of(&rn.win, t)
	if !found {
		return false
	}
	switch window_settle(&rn.win, slot, t, true, window_escaped(c.data)) {
	case .Committed:
		flowcore.sched_remove_live(&rn.sched, t)
		copy(rn.win_res[int(t.item) * MAX_TEXT_BYTES:], c.data)
		rn.win_len[t.item] = u32(len(c.data))
		if plan_node_kind(rn.plan, t.step) == .Agent {
			usage_collect(rn.collector, rn.run_id, t, c.usage, c.recovery)
		}
		return true
	case .Limit:
		rn.win_limit = true
		sched_stop(&rn.sched, .Failed)
	case .Failed, .Drained, .Ignored:
		sched_stop(&rn.sched, .Internal)
	}
	signal_stop(rn)
	return true
}

@(private)
window_slot_of :: proc(w: ^Window, t: Ticket) -> (u32, bool) {
	for i in 0 ..< MAX_CONCURRENCY {
		if w.slots[i].busy && w.slots[i].ticket == t {
			return u32(i), true
		}
	}
	return 0, false
}

// Bytes of one quoted and escaped string exactly as emit_string writes it.
@(private)
window_escaped :: proc(text: []u8) -> u32 {
	n: u32 = 2
	for b in text {
		switch {
		case b == '"' || b == '\\':
			n += 2
		case b < 0x20:
			n += 6
		case:
			n += 1
		}
	}
	return n
}

// The next ticket of the live window, if any. A join is encoded into the
// inactive buffer first and published only after the claim succeeded.
@(private)
window_next :: proc(rn: ^Runner) -> (Ticket, bool) {
	w := &rn.win
	s := &rn.sched
	if window_join_ready(w) {
		return window_join(rn)
	}
	t, slot, r := window_issue(w, &s.used, s.limit)
	switch r {
	case .Issued:
		if window_start(w, slot, t) != .Authorized {
			sched_stop(s, .Internal)
			return {}, false
		}
		flowcore.sched_add_live(s, t)
		return t, true
	case .No_Credit:
		window_stop(w, .Step_Limit)
		sched_stop(s, .Step_Limit)
	case .Full, .Exhausted, .Stopped, .Not_Running:
	}
	return {}, false
}

@(private)
window_join :: proc(rn: ^Runner) -> (Ticket, bool) {
	w := &rn.win
	s := &rn.sched
	next := 1 - rn.cur_idx
	size, encoded := window_encode(rn, rn.cur[next][:])
	if !encoded {
		window_stop(w, .Internal)
		sched_stop(s, .Internal)
		return {}, false
	}
	t, r := window_claim_join(w, &s.used, s.limit)
	if r != .Claimed {
		window_stop(w, .Step_Limit)
		sched_stop(s, .Step_Limit)
		return {}, false
	}
	// The join is ordinary work from here on. Clear the wave first.
	t.wave, t.item = 0, 0
	rn.cur_idx, rn.cur_len = next, size
	s.joins += 1
	flowcore.sched_add_live(s, t)
	window_close(w)
	return t, true
}

// Compact JSON string array of the committed results in input order.
@(private)
window_encode :: proc(rn: ^Runner, dst: []u8) -> (size: int, ok: bool) {
	row := rn.wset.rows[rn.wave_src]
	pos := 0
	flowcore.emit(dst, &pos, '[') or_return
	for i in 0 ..< int(row.n) {
		if i > 0 {
			flowcore.emit(dst, &pos, ',') or_return
		}
		text := rn.win_res[i * MAX_TEXT_BYTES:][:rn.win_len[i]]
		flowcore.emit_string(dst, &pos, text) or_return
	}
	flowcore.emit(dst, &pos, ']') or_return
	return pos, true
}
