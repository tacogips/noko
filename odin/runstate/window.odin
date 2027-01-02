package runstate

import fc "../flowcore"

// Durable sliding window cursor (docs/migration/noko-window-durable.md).
// Pure fold of committed window records over the admitted flowcore decisions.
// No IO, no allocation, no clock. The cursor is never serialized. It is always
// rebuilt from the selected prefix, so a restart cannot invent a start.
// The record codec, host binding and driver are not part of this stage.

Window_Op :: enum u8 {Open, Issue, Dispatch, Settle, Claim, Stop}

// One committed window fact. Recorded identities are compared against the
// recomputed decision and any difference rejects the whole prefix.
Window_Event :: struct {
	op: Window_Op,
	ticket: fc.Ticket,
	slot: u32,
	ok: bool,
	escaped: u32,
	cause: fc.Window_Stop,
	n, c, worker, join: u32, // Open only
}

Window_Cursor :: struct {
	window: fc.Window,
	used, limit: u32,
}

// The state after the source step succeeded. `used` includes the source serial.
window_cursor_init :: proc(source_serial, used, limit: u32) -> Window_Cursor {
	return {used = used, limit = limit, window = {id = source_serial}}
}

Window_Apply :: enum u8 {Applied, Rejected}

window_apply :: proc(c: ^Window_Cursor, run_id: u64, e: Window_Event) -> Window_Apply {
	if c == nil {return .Rejected}
	w := &c.window
	switch e.op {
	case .Open:
		if w.phase != .Idle {return .Rejected}
		if fc.window_open(w, run_id, w.id, e.worker, e.join, e.n, e.c, c.used, c.limit) != .Opened {return .Rejected}
	case .Issue:
		t, slot, r := fc.window_issue(w, &c.used, c.limit)
		if r != .Issued || t != e.ticket || slot != e.slot {return .Rejected}
	case .Dispatch:
		// A stopped window never grants a start, even to an exact reserved ticket.
		if w.phase != .Running {return .Rejected}
		if fc.window_start(w, e.slot, e.ticket) != .Authorized {return .Rejected}
	case .Settle:
		switch fc.window_settle(w, e.slot, e.ticket, e.ok, e.escaped) {
		case .Committed:
			if !e.ok {return .Rejected}
		case .Failed:
			if e.ok {return .Rejected}
		case .Limit, .Drained:
		case .Ignored:
			return .Rejected
		}
	case .Claim:
		t, r := fc.window_claim_join(w, &c.used, c.limit)
		if r != .Claimed || t != e.ticket {return .Rejected}
	case .Stop:
		if w.phase != .Running || e.cause == .None {return .Rejected}
		fc.window_stop(w, e.cause)
	}
	return .Applied if fc.window_invariant(w) else .Rejected
}

// Folds a whole prefix. On rejection the cursor is unspecified and `applied`
// is the count of events accepted before the first bad record.
window_fold :: proc(c: ^Window_Cursor, run_id: u64, events: []Window_Event) -> (applied: int, ok: bool) {
	for e in events {
		if window_apply(c, run_id, e) != .Applied {return applied, false}
		applied += 1
	}
	return applied, true
}

Window_Next :: enum u8 {
	Open_Window,
	Issue,        // a free slot and unissued indices remain
	Claim_Join,   // all indices committed
	Join_Claimed, // the join dispatch belongs to the ordinary path
	Ambiguous,    // a dispatched attempt has no committed completion
	Replace,      // only Reserved attempts, replace them as one fenced set
	Stopped,
}

// The decision after a restart. A Dispatch without a completion is never
// repeated. Reserved attempts keep serial and index, so replacement debits nothing.
window_next :: proc(c: ^Window_Cursor) -> Window_Next {
	w := &c.window
	switch w.phase {
	case .Idle, .Closed: return .Open_Window
	case .Stopped: return .Stopped
	case .Running:
	}
	if w.joined {return .Join_Claimed}
	busy, started: u32
	for i in 0 ..< fc.MAX_CONCURRENCY {
		if w.slots[i].busy {
			busy += 1
			if w.slots[i].started {started += 1}
		}
	}
	if started > 0 {return .Ambiguous}
	if busy > 0 {return .Replace}
	if fc.window_join_ready(w) {return .Claim_Join}
	return .Issue
}
