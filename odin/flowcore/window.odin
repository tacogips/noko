package flowcore

// Sliding fanout decision kernel (docs/migration/noko-fanout-window.md).
// Pure code. No IO, no allocation, no clock. The coordinator orders every call.
// The legacy Sched, Wave, MAX_ITEMS and batch semantics are untouched. A window
// is an opt-in wave of 0 through WINDOW_MAX_ITEMS items with capacity 1 or 2.
//
// Invariants while Running
//   issued indices are exactly [0,next)
//   done + live = next <= n and live <= c
//   the join claim is consumed at most once and only when done = n
//   spent <= reserve = n + 1 and every debit raises `used` by one
// Invariants while Stopped
//   done + live + dropped = next, where dropped counts issued indices whose
//   slot was freed without a commit. Running never has dropped indices.
//   A join claim consumed before the stop stays consumed with done = n.

WINDOW_MAX_ITEMS :: 254
WINDOW_MAX_RESULT_BYTES :: MAX_JOINED_BYTES

Window_Phase :: enum u8 {
	Idle,
	Running,
	Stopped,
	Closed,
}

Window_Stop :: enum u8 {
	None,
	Failed,
	Cancelled,
	Timeout,
	Limit,
	Out_Of_Memory,
	Step_Limit,
	Internal,
}

Window_Slot :: struct {
	busy:    bool,
	started: bool,
	ticket:  Ticket,
}

Window :: struct {
	phase:       Window_Phase,
	stop:        Window_Stop,
	run_id:      u64,
	id:          u32, // serial of the source step
	worker:      u32,
	join:        u32,
	n:           u32,
	c:           u32,
	next:        u32,
	done:        u32,
	dropped:     u32, // issued indices released without a commit
	live:        u32,
	reserve:     u32,
	spent:       u32,
	joined:      bool, // the join claim was consumed
	bytes:       u32, // escaped array bytes committed so far
	committed:   [(WINDOW_MAX_ITEMS + 63) / 64]u64,
	slots:       [MAX_CONCURRENCY]Window_Slot,
}

// Room for source, all workers and join in the budget. Prior steps stay charged.
window_room :: proc "contextless" (used, limit: u32, n: u32) -> bool {
	lim := min(limit, u32(MAX_BUDGET))
	if used > lim || n > WINDOW_MAX_ITEMS { return false }
	return u64(n) + 2 <= u64(lim - used)
}

Window_Open :: enum u8 {
	Opened,
	Invalid,
	Step_Limit,
}

// Called after the source step succeeded. `used` already includes the source,
// whose serial is the wave ID. Reserves n workers and one join.
window_open :: proc "contextless" (w: ^Window, run_id: u64, source_serial, worker, join, n, c, used, limit: u32) -> Window_Open {
	if w == nil || w.phase == .Running || w.phase == .Stopped { return .Invalid }
	if run_id == 0 || source_serial == 0 || source_serial > used { return .Invalid }
	if n > WINDOW_MAX_ITEMS || c < 1 || c > MAX_CONCURRENCY { return .Invalid }
	lim := min(limit, u32(MAX_BUDGET))
	if used > lim { return .Step_Limit }
	if u64(n) + 1 > u64(lim - used) { return .Step_Limit }
	w^ = Window {
		phase   = .Running,
		run_id  = run_id,
		id      = source_serial,
		worker  = worker,
		join    = join,
		n       = n,
		c       = c,
		reserve = n + 1,
		bytes   = 2,
	}
	return .Opened
}

Window_Issue :: enum u8 {
	Issued,
	Full,      // no free slot, wait for a settle
	Exhausted, // every index is already issued
	Stopped,
	Not_Running,
	No_Credit,
}

// Issues the next index into the lowest free slot. Debits one. The ticket is
// recorded before start authority is granted.
window_issue :: proc "contextless" (w: ^Window, used: ^u32, limit: u32) -> (t: Ticket, slot: u32, r: Window_Issue) {
	if w == nil || used == nil || w.phase == .Idle || w.phase == .Closed { return {}, 0, .Not_Running }
	if w.phase == .Stopped { return {}, 0, .Stopped }
	if w.next >= w.n { return {}, 0, .Exhausted }
	if w.live >= w.c { return {}, 0, .Full }
	if w.spent >= w.reserve || used^ >= min(limit, u32(MAX_BUDGET)) { return {}, 0, .No_Credit }
	for i in 0 ..< w.c {
		if !w.slots[i].busy {
			used^ += 1
			w.spent += 1
			t = Ticket{run_id = w.run_id, serial = used^, step = w.worker, wave = w.id, item = w.next}
			w.slots[i] = Window_Slot{busy = true, ticket = t}
			w.next += 1
			w.live += 1
			return t, i, .Issued
		}
	}
	return {}, 0, .Full
}

Window_Start :: enum u8 {
	Authorized,
	Duplicate,
	Unknown,
}

// Consumes start authority once. A duplicate never launches and never debits.
window_start :: proc "contextless" (w: ^Window, slot: u32, t: Ticket) -> Window_Start {
	if w == nil || slot >= MAX_CONCURRENCY || !w.slots[slot].busy || w.slots[slot].ticket != t { return .Unknown }
	if w.slots[slot].started { return .Duplicate }
	w.slots[slot].started = true
	return .Authorized
}

// The first terminal claim wins. Later claims change nothing.
window_stop :: proc "contextless" (w: ^Window, cause: Window_Stop) {
	if w == nil || w.phase != .Running || cause == .None { return }
	w.phase = .Stopped
	w.stop = cause
}

// A refused start frees nothing and stops the wave. No phantom join follows.
window_start_refused :: proc "contextless" (w: ^Window, slot: u32, t: Ticket, cause: Window_Stop) {
	if w == nil || slot >= MAX_CONCURRENCY || !w.slots[slot].busy || w.slots[slot].ticket != t { return }
	window_stop(w, cause)
	w.dropped += 1
	window_release(w, slot)
}

@(private)
window_release :: proc "contextless" (w: ^Window, slot: u32) {
	w.slots[slot] = {}
	w.live -= 1
}

Window_Settle :: enum u8 {
	Committed, // valid success, stored once by index
	Failed,    // valid failure, the wave is stopped
	Drained,   // valid receipt after stop, slot freed and result discarded
	Ignored,   // stale, forged, repeated, unstarted or revoked
	Limit,     // escaped join bytes exceed the ceiling, the wave is stopped
}

// Escaped byte length of one item as the existing encoder counts it.
// `escaped` includes the two quotes and every escape expansion.
window_settle :: proc "contextless" (w: ^Window, slot: u32, t: Ticket, ok: bool, escaped: u32) -> Window_Settle {
	if w == nil || w.phase == .Idle || w.phase == .Closed || slot >= MAX_CONCURRENCY { return .Ignored }
	s := &w.slots[slot]
	if !s.busy || !s.started || s.ticket != t || t.run_id != w.run_id || t.wave != w.id || t.step != w.worker { return .Ignored }
	idx := t.item
	if idx >= w.n { return .Ignored }
	if w.phase == .Stopped {
		w.dropped += 1
		window_release(w, slot)
		return .Drained
	}
	if !ok {
		window_stop(w, .Failed)
		w.dropped += 1
		window_release(w, slot)
		return .Failed
	}
	add := u64(escaped)
	if w.done > 0 { add += 1 } // comma
	if add > u64(WINDOW_MAX_RESULT_BYTES) - u64(w.bytes) {
		window_stop(w, .Limit)
		w.dropped += 1
		window_release(w, slot)
		return .Limit
	}
	word, bit := idx / 64, idx % 64
	if w.committed[word] & (u64(1) << bit) != 0 { return .Ignored }
	w.committed[word] |= u64(1) << bit
	w.bytes += u32(add)
	w.done += 1
	window_release(w, slot)
	return .Committed
}

// A committed index. Used by the binding to read results in input order.
window_committed :: proc "contextless" (w: ^Window, idx: u32) -> bool {
	if w == nil || idx >= w.n { return false }
	return w.committed[idx / 64] & (u64(1) << (idx % 64)) != 0
}

// Only a running wave with all n committed may consume its one join claim.
window_join_ready :: proc "contextless" (w: ^Window) -> bool {
	return w != nil && w.phase == .Running && !w.joined && w.done == w.n && w.live == 0
}

Window_Join :: enum u8 {
	Claimed,
	Not_Ready,
	No_Credit,
}

// Consumes the join claim. Zero items give the join immediately.
window_claim_join :: proc "contextless" (w: ^Window, used: ^u32, limit: u32) -> (t: Ticket, r: Window_Join) {
	if used == nil || !window_join_ready(w) { return {}, .Not_Ready }
	if w.spent >= w.reserve || used^ >= min(limit, u32(MAX_BUDGET)) { return {}, .No_Credit }
	used^ += 1
	w.spent += 1
	w.joined = true
	return Ticket{run_id = w.run_id, serial = used^, step = w.join, wave = w.id, item = 0}, .Claimed
}

// Clears the wave before ordinary routing resumes. Allowed after the join
// claim or after a stop once every live job was physically joined.
window_close :: proc "contextless" (w: ^Window) -> bool {
	if w == nil { return false }
	if w.phase == .Running && w.joined {
		w^ = Window{phase = .Closed}
		return true
	}
	if w.phase == .Stopped && w.live == 0 {
		w^ = Window{phase = .Closed, stop = w.stop}
		return true
	}
	return false
}

// True when no started job may still run.
window_drained :: proc "contextless" (w: ^Window) -> bool {
	return w != nil && w.live == 0
}

// Checked invariant used by tests and the replay package.
window_invariant :: proc "contextless" (w: ^Window) -> bool {
	if w == nil { return false }
	if w.phase == .Idle || w.phase == .Closed { return true }
	if w.live > w.c || w.next > w.n || w.c < 1 || w.c > MAX_CONCURRENCY { return false }
	if u64(w.done) + u64(w.live) + u64(w.dropped) != u64(w.next) { return false }
	if w.spent > w.reserve || w.reserve != w.n + 1 { return false }
	if w.spent != w.next + (w.joined ? 1 : 0) { return false }
	if w.phase == .Running && (w.stop != .None || w.dropped != 0) { return false }
	if w.phase == .Stopped && w.stop == .None { return false }
	if w.joined && (w.done != w.n || w.dropped != 0) { return false }
	if w.bytes < 2 || u64(w.bytes) > u64(WINDOW_MAX_RESULT_BYTES) { return false }
	set: u32
	for idx in 0 ..< w.n {
		if window_committed(w, idx) {
			if idx >= w.next { return false }
			set += 1
		}
	}
	if set != w.done { return false }
	busy: u32
	for i in 0 ..< MAX_CONCURRENCY {
		if !w.slots[i].busy { continue }
		busy += 1
		item := w.slots[i].ticket.item
		if u32(i) >= w.c || item >= w.next || window_committed(w, item) { return false }
		for j in 0 ..< i {
			if w.slots[j].busy && w.slots[j].ticket.item == item { return false }
		}
	}
	return busy == w.live
}
