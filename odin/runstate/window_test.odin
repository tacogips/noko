#+test
package runstate

import "core:testing"
import fc "../flowcore"

@(private = "file")
RUN :: u64(9)
@(private = "file")
WORKER :: u32(5)
@(private = "file")
JOIN :: u32(6)
@(private = "file")
SOURCE :: u32(1)

@(private = "file")
Log :: struct {
	events: [1024]Window_Event,
	n: int,
}

@(private = "file")
push :: proc(l: ^Log, e: Window_Event) {
	l.events[l.n] = e
	l.n += 1
}

// Live driver. Records every committed fact exactly as the host would.
// `order` lists the indices to settle, in completion order, once all are issued
// or the window is full. Returns false if the live decisions refuse.
@(private = "file")
run_live :: proc(l: ^Log, live: ^Window_Cursor, n, c, limit: u32, reverse: bool) -> bool {
	live^ = window_cursor_init(SOURCE, 1, limit)
	open := Window_Event{op = .Open, n = n, c = c, worker = WORKER, join = JOIN}
	if window_apply(live, RUN, open) != .Applied {return false}
	push(l, open)
	for {
		// Refill every free slot at once, without waiting for siblings.
		for {
			t, slot, r := fc.window_issue(&live.window, &live.used, limit)
			if r != .Issued {break}
			push(l, {op = .Issue, ticket = t, slot = slot})
			if fc.window_start(&live.window, slot, t) != .Authorized {return false}
			push(l, {op = .Dispatch, ticket = t, slot = slot})
		}
		// Settle the lowest or highest busy index.
		pick := -1
		for i in 0 ..< int(c) {
			s := live.window.slots[i]
			if !s.busy {continue}
			if pick < 0 || (s.ticket.item < live.window.slots[pick].ticket.item) != reverse {pick = i}
		}
		if pick < 0 {break}
		s := live.window.slots[pick]
		if fc.window_settle(&live.window, u32(pick), s.ticket, true, 3) != .Committed {return false}
		push(l, {op = .Settle, ticket = s.ticket, slot = u32(pick), ok = true, escaped = 3})
	}
	t, r := fc.window_claim_join(&live.window, &live.used, limit)
	if r != .Claimed {return false}
	push(l, {op = .Claim, ticket = t})
	return true
}

@(test)
window_fold_matches_live_for_every_cut_and_size :: proc(t: ^testing.T) {
	log := new(Log)
	defer free(log)
	for n in ([]u32{0, 1, 2, 9, 17, 254}) {
		for c in 1 ..= u32(2) {
			for rev in 0 ..< 2 {
				log.n = 0
				live: Window_Cursor
				ok := run_live(log, &live, n, c, 256, rev == 1)
				testing.expectf(t, ok, "live n=%d c=%d", n, c)
				if !ok {continue}
				testing.expect_value(t, live.used, n + 2)
				testing.expect(t, live.window.joined && live.window.done == n, "joined with full coverage")
				// Every restart cut folds to the state that was live there,
				// and only prefix growth changes it.
				step := 1 if n < 20 else 37
				for cut := 1; cut <= log.n; cut += step {
					a: Window_Cursor = window_cursor_init(SOURCE, 1, 256)
					b: Window_Cursor = window_cursor_init(SOURCE, 1, 256)
					applied, fok := window_fold(&a, RUN, log.events[:cut])
					testing.expect(t, fok && applied == cut, "prefix folds")
					// Folding in two halves equals one pass.
					half := cut / 2
					_, ok1 := window_fold(&b, RUN, log.events[:half])
					_, ok2 := window_fold(&b, RUN, log.events[half:cut])
					testing.expect(t, ok1 && ok2 && a == b, "split fold equals one pass")
				}
				full := window_cursor_init(SOURCE, 1, 256)
				_, fok := window_fold(&full, RUN, log.events[:log.n])
				testing.expect(t, fok && full == live, "full fold equals live")
			}
		}
	}
}

@(test)
window_restart_decisions_never_repeat_a_start :: proc(t: ^testing.T) {
	log := new(Log)
	defer free(log)
	live: Window_Cursor
	testing.expect(t, run_live(log, &live, 3, 2, 256, false), "live")
	// Events: Open, Issue0, Dispatch0, Issue1, Dispatch1, Settle0, Issue2, Dispatch2, ...
	next :: proc(l: ^Log, cut: int) -> (Window_Next, Window_Cursor) {
		c := window_cursor_init(SOURCE, 1, 256)
		window_fold(&c, RUN, l.events[:cut])
		return window_next(&c), c
	}
	r0, _ := next(log, 0)
	testing.expect_value(t, r0, Window_Next.Open_Window)
	r1, _ := next(log, 1)
	testing.expect_value(t, r1, Window_Next.Issue)
	// Cut after Issue and before Dispatch. Only Reserved, replace without debit.
	r2, c1 := next(log, 2)
	testing.expect_value(t, r2, Window_Next.Replace)
	testing.expect_value(t, c1.used, u32(2))
	// Cut after Dispatch. The unresolved attempt freezes as ambiguous.
	r3, _ := next(log, 3)
	testing.expect_value(t, r3, Window_Next.Ambiguous)
	// After the second dispatch and the first settle a sibling is still dispatched.
	r6, _ := next(log, 6)
	testing.expect_value(t, r6, Window_Next.Ambiguous)
	// After the last settle the window asks for the join once.
	rj, _ := next(log, log.n - 1)
	testing.expect_value(t, rj, Window_Next.Claim_Join)
	rc, c3 := next(log, log.n)
	testing.expect_value(t, rc, Window_Next.Join_Claimed)
	// Refold of the claimed prefix refuses a second claim.
	_, cr := fc.window_claim_join(&c3.window, &c3.used, 256)
	testing.expect_value(t, cr, fc.Window_Join.Not_Ready)
	// Empty list. Join is the only step after open.
	empty: Log
	e: Window_Cursor
	testing.expect(t, run_live(&empty, &e, 0, 1, 256, false), "empty live")
	testing.expect_value(t, empty.n, 2)
	ec := window_cursor_init(SOURCE, 1, 256)
	window_fold(&ec, RUN, empty.events[:1])
	testing.expect_value(t, window_next(&ec), Window_Next.Claim_Join)
}

@(test)
window_fold_rejects_forged_stale_and_budget_records :: proc(t: ^testing.T) {
	log := new(Log)
	defer free(log)
	live: Window_Cursor
	testing.expect(t, run_live(log, &live, 3, 1, 256, false), "live")
	reject :: proc(t: ^testing.T, l: ^Log, at: int, e: Window_Event, why: string) {
		c := window_cursor_init(SOURCE, 1, 256)
		k, ok := window_fold(&c, RUN, l.events[:at])
		testing.expect(t, ok && k == at, "prefix")
		testing.expect_value(t, window_apply(&c, RUN, e), Window_Apply.Rejected)
		_ = why
	}
	// Events: 0 Open, 1 Issue0, 2 Dispatch0, 3 Settle0, 4 Issue1 ...
	forged := log.events[1]
	forged.ticket.item = 2
	reject(t, log, 1, forged, "forged index")
	wrong_slot := log.events[1]
	wrong_slot.slot = 1
	reject(t, log, 1, wrong_slot, "wrong slot")
	reject(t, log, 2, log.events[1], "duplicate issue while full")
	reject(t, log, 3, log.events[2], "duplicate dispatch")
	reject(t, log, 2, log.events[3], "settle before dispatch")
	stale := log.events[3]
	stale.ticket.serial += 7
	reject(t, log, 3, stale, "stale ticket")
	reject(t, log, 4, log.events[3], "settle twice")
	early := Window_Event{op = .Claim}
	reject(t, log, 4, early, "claim before coverage")
	reject(t, log, 0, log.events[1], "issue before open")
	// A second Open while running is refused.
	reject(t, log, 1, log.events[0], "double open")
	// Budget. 3 workers need 5 with source and join, 4 do not fit.
	short := window_cursor_init(SOURCE, 1, 4)
	testing.expect_value(t, window_apply(&short, RUN, log.events[0]), Window_Apply.Rejected)
	exact := window_cursor_init(SOURCE, 1, 5)
	testing.expect_value(t, window_apply(&exact, RUN, log.events[0]), Window_Apply.Applied)
}

@(test)
window_failure_and_cancel_stop_fold_without_a_join :: proc(t: ^testing.T) {
	c := window_cursor_init(SOURCE, 1, 256)
	open := Window_Event{op = .Open, n = 4, c = 2, worker = WORKER, join = JOIN}
	testing.expect_value(t, window_apply(&c, RUN, open), Window_Apply.Applied)
	c = window_cursor_init(SOURCE, 1, 256)
	events: [8]Window_Event
	events[0] = open
	events[1] = {op = .Issue, ticket = {run_id = RUN, serial = 2, step = WORKER, wave = 1, item = 0}, slot = 0}
	events[2] = {op = .Dispatch, ticket = events[1].ticket, slot = 0}
	events[3] = {op = .Issue, ticket = {run_id = RUN, serial = 3, step = WORKER, wave = 1, item = 1}, slot = 1}
	events[4] = {op = .Dispatch, ticket = events[3].ticket, slot = 1}
	events[5] = {op = .Settle, ticket = events[1].ticket, slot = 0, ok = false}
	k, ok := window_fold(&c, RUN, events[:6])
	testing.expect(t, ok && k == 6, "failure folds")
	testing.expect_value(t, window_next(&c), Window_Next.Stopped)
	testing.expect_value(t, c.window.stop, fc.Window_Stop.Failed)
	// The sibling drains without publication or refill.
	events[6] = {op = .Settle, ticket = events[3].ticket, slot = 1, ok = true, escaped = 3}
	_, ok = window_fold(&c, RUN, events[6:7])
	testing.expect(t, ok, "drain folds")
	testing.expect_value(t, c.window.live, u32(0))
	testing.expect_value(t, c.window.done, u32(0))
	testing.expect_value(t, c.used, u32(3))
	// No claim after a stop and no new issue.
	testing.expect_value(t, window_apply(&c, RUN, {op = .Claim}), Window_Apply.Rejected)
	_, _, r := fc.window_issue(&c.window, &c.used, 256)
	testing.expect_value(t, r, fc.Window_Issue.Stopped)
	// Cancellation wins over a later stop and the first cause stays.
	d := window_cursor_init(SOURCE, 1, 256)
	window_fold(&d, RUN, events[:1])
	testing.expect_value(t, window_apply(&d, RUN, {op = .Stop, cause = .Cancelled}), Window_Apply.Applied)
	testing.expect_value(t, window_apply(&d, RUN, {op = .Stop, cause = .Timeout}), Window_Apply.Rejected)
	testing.expect_value(t, d.window.stop, fc.Window_Stop.Cancelled)

	// A reserved, unstarted ticket never gains a start after any terminal cause.
	causes := [?]fc.Window_Stop{.Cancelled, .Failed, .Timeout}
	for cause in causes {
		s := window_cursor_init(SOURCE, 1, 256)
		pre: [4]Window_Event
		pre[0] = open
		pre[1] = {op = .Issue, ticket = {run_id = RUN, serial = 2, step = WORKER, wave = 1, item = 0}, slot = 0}
		pre[2] = {op = .Issue, ticket = {run_id = RUN, serial = 3, step = WORKER, wave = 1, item = 1}, slot = 1}
		pre[3] = {op = .Dispatch, ticket = pre[1].ticket, slot = 0}
		_, pok := window_fold(&s, RUN, pre[:])
		testing.expect(t, pok, "prefix folds")
		testing.expect_value(t, window_apply(&s, RUN, {op = .Stop, cause = cause}), Window_Apply.Applied)
		before := s
		retry := Window_Event{op = .Dispatch, ticket = pre[2].ticket, slot = 1}
		// The refusal repeats and leaves no state and no debit behind.
		for _ in 0 ..< 2 {
			testing.expect_value(t, window_apply(&s, RUN, retry), Window_Apply.Rejected)
			testing.expect(t, s == before, "refused dispatch changes nothing")
			testing.expect_value(t, s.used, before.used)
		}
		testing.expect_value(t, window_apply(&s, RUN, {op = .Claim}), Window_Apply.Rejected)
		testing.expect(t, s == before, "claim after stop changes nothing")
		testing.expect_value(t, window_apply(&s, RUN, retry), Window_Apply.Rejected)
	}
	// Failure of a started sibling stops the window and the reserved ticket stays unstarted.
	f := window_cursor_init(SOURCE, 1, 256)
	ev: [6]Window_Event
	ev[0] = open
	ev[1] = {op = .Issue, ticket = {run_id = RUN, serial = 2, step = WORKER, wave = 1, item = 0}, slot = 0}
	ev[2] = {op = .Issue, ticket = {run_id = RUN, serial = 3, step = WORKER, wave = 1, item = 1}, slot = 1}
	ev[3] = {op = .Dispatch, ticket = ev[1].ticket, slot = 0}
	ev[4] = {op = .Settle, ticket = ev[1].ticket, slot = 0, ok = false}
	_, fok := window_fold(&f, RUN, ev[:5])
	testing.expect(t, fok, "failed sibling folds")
	snap := f
	ev[5] = {op = .Dispatch, ticket = ev[2].ticket, slot = 1}
	testing.expect_value(t, window_apply(&f, RUN, ev[5]), Window_Apply.Rejected)
	testing.expect(t, f == snap, "no start after failure")
}

@(test)
window_fold_refuses_foreign_run_empty_cause_and_byte_overflow :: proc(t: ^testing.T) {
	log := new(Log)
	defer free(log)
	live: Window_Cursor
	testing.expect(t, run_live(log, &live, 2, 1, 256, false), "live")
	// A prefix recorded under one run never folds under another run.
	other_run := window_cursor_init(SOURCE, 1, 256)
	testing.expect_value(t, window_apply(&other_run, RUN + 1, log.events[0]), Window_Apply.Applied)
	testing.expect_value(t, window_apply(&other_run, RUN + 1, log.events[1]), Window_Apply.Rejected)
	// A stop needs a running window and a real cause.
	idle := window_cursor_init(SOURCE, 1, 256)
	testing.expect_value(t, window_apply(&idle, RUN, {op = .Stop, cause = .Failed}), Window_Apply.Rejected)
	running := window_cursor_init(SOURCE, 1, 256)
	testing.expect_value(t, window_apply(&running, RUN, log.events[0]), Window_Apply.Applied)
	testing.expect_value(t, window_apply(&running, RUN, {op = .Stop}), Window_Apply.Rejected)
	testing.expect_value(t, running.window.phase, fc.Window_Phase.Running)
	// An item at the join byte ceiling stops the window and commits nothing.
	big := window_cursor_init(SOURCE, 1, 256)
	_, ok := window_fold(&big, RUN, log.events[:3])
	testing.expect(t, ok, "open, issue and dispatch fold")
	over := Window_Event{op = .Settle, ticket = log.events[1].ticket, slot = 0, ok = true, escaped = u32(fc.WINDOW_MAX_RESULT_BYTES)}
	testing.expect_value(t, window_apply(&big, RUN, over), Window_Apply.Applied)
	testing.expect_value(t, big.window.stop, fc.Window_Stop.Limit)
	testing.expect_value(t, big.window.done, u32(0))
	testing.expect_value(t, window_next(&big), Window_Next.Stopped)
}
