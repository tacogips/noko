package runstate

import fc "../flowcore"

// Executable committed transition of a durable window
// (docs/migration/noko-window-durable.md, One committed cursor and Transition
// contract). One pure function proposes a record from the head, applies it to
// the inactive scratch and is also the function that proves a stored record.
// Live proposal, append validation and prefix replay therefore cannot differ.
//
// What it consumes. A head Workspace paired with its Window_Cache, the immutable
// plan and the read-only Window_View of the same checked plan. The view gives the
// operand count, the capacity and the operand text, so no fixed eight item array
// is used for the window. No clock, no IO, no pointer enters committed state.
//
// What the host adapts. The runstore callbacks carry no payload, so the host
// keeps the staged agent bytes of the record in its callback context and passes
// them in. The host also owns both caches and swaps them with the workspaces
// only after an acknowledged commit. This file imports neither runstore nor IO.

Window_Env :: struct {
	plan: ^fc.Plan,
	view: fc.Window_View, // borrowed from the checked owner until it is released
}

// Why a stored or proposed record was not accepted. The host maps these onto its
// own reasons. Any value except Ok leaves the head and its cache untouched and
// revokes the scratch pair.
Window_Verdict :: enum u8 {
	Ok,
	Invalid,  // malformed, wrong view, wrong plan or an unusable pair
	Identity, // the record belongs to another run or policy
	Stale,    // wrong revision, or a key that is not an active attempt
	Frozen,   // the head is already terminal
	Limit,    // the revision ceiling
	Mismatch, // a valid record that differs from the recomputed one
}

// The single supported source of the plan, checked against the view. The view
// must be built from this plan and describe exactly one source, the entry step.
@(private)
window_shape :: proc(env: Window_Env) -> (shape: fc.Window_Shape, ok: bool) {
	p := env.plan
	if p == nil || !p.admitted || p.n_steps != 3 || env.view.plan != p || fc.window_view_sources(env.view) != 1 {return {}, false}
	s, r := fc.window_view_source(env.view, 0)
	if r != .Ok || s.step != p.entry || s.count > fc.WINDOW_MAX_ITEMS || s.capacity < 1 || s.capacity > fc.MAX_CONCURRENCY ||
	   s.worker == s.join || s.worker >= fc.MAX_STEPS || s.join >= fc.MAX_STEPS {return {}, false}
	return s, true
}

// Exact key lookup that does not use the legacy eight item bound. The scheduler
// live set is kept equal to the active entries, so both must agree.
@(private)
window_slot :: proc(s: ^Workspace, key: Key, phase: Active_Phase) -> (index: int, ok: bool) {
	if s.active_n < 0 || s.active_n > len(s.active) {return 0, false}
	return worker_slot_with_bound(s.header, &s.scheduler, s.active[:s.active_n], key, phase, fc.WINDOW_MAX_ITEMS)
}

// The cache slot that holds this ticket, if any.
@(private)
window_cursor_slot :: proc(w: ^fc.Window, t: fc.Ticket) -> (slot: u32, ok: bool) {
	for i in 0 ..< fc.MAX_CONCURRENCY {
		if w.slots[i].busy && w.slots[i].ticket == t {return u32(i), true}
	}
	return 0, false
}

// A running head and its cache must describe one state. Every busy slot has one
// active entry of the same ticket, started exactly when it was dispatched. The
// only other entry is the one join, and only after the claim.
@(private)
window_sync_ok :: proc(s: ^Workspace, c: ^Window_Cache) -> bool {
	if s.active_n < 0 || s.active_n > len(s.active) || int(s.scheduler.live_n) != s.active_n {return false}
	if !c.opened {return c.cursor == Window_Cursor{} && c.refs == [fc.WINDOW_MAX_ITEMS]Ref{}}
	w := &c.cursor.window
	if w.phase != .Running || c.cursor.used != s.scheduler.used || c.cursor.limit != s.header.limit ||
	   w.run_id != s.header.identity.run_id || !fc.window_invariant(w) {return false}
	busy := 0
	for i in 0 ..< fc.MAX_CONCURRENCY {
		slot := w.slots[i]
		if !slot.busy {continue}
		busy += 1
		found := false
		for j in 0 ..< s.active_n {
			e := s.active[j]
			if e.key.ticket != slot.ticket {continue}
			retained := e.retained_dispatch_revision != 0
			if retained && (s.header.watch != .Window || e.phase != .Reserved ||
			   e.retained_dispatch_revision >= e.reservation_revision) {return false}
			if found || ((e.phase == .Dispatched) || retained) != slot.started {return false}
			found = true
		}
		if !found {return false}
	}
	joins := 0
	for j in 0 ..< s.active_n {
		entry := s.active[j]
		t := entry.key.ticket
		if t.step == w.join && t.wave == w.id {
			if entry.retained_dispatch_revision != 0 {return false}
			joins += 1
		}
	}
	return joins == s.active_n - busy && joins <= 1 && (joins == 0 || w.joined)
}

@(private)
window_sync_live :: proc(s: ^Workspace) {
	sc := &s.scheduler
	if sc.phase != .Running {return}
	sc.live = {}
	sc.live_n = u32(s.active_n)
	for i in 0 ..< s.active_n {sc.live[i] = s.active[i].key.ticket}
}

@(private)
window_stop_of :: proc(c: Cause) -> fc.Window_Stop {
	switch c {
	case .Failed: return .Failed
	case .Cancelled: return .Cancelled
	case .Timeout, .Stalled: return .Timeout
	case .Step_Limit: return .Step_Limit
	case .Out_Of_Memory: return .Out_Of_Memory
	case .Internal, .Ambiguous, .Exhausted: return .Internal
	case .Succeeded, .None: return .None
	}
	return .Internal
}

// Escaped length of one item inside the compact array, both quotes included.
// Matches the encoder of the join and the byte accounting of the kernel.
window_escaped_len :: proc(b: []u8) -> u32 {
	n := 2
	for c in b {
		if c == '"' || c == 92 {n += 2}
		else if c < 32 {n += 6}
		else {n += 1}
	}
	return u32(n)
}

// Assembles the join input in the workspace text by index. The result must have
// exactly the length the kernel charged for the committed items.
@(private)
window_join_array :: proc(s: ^Workspace, c: ^Window_Cache, n: u32) -> bool {
	hex := "0123456789abcdef"
	if n > fc.WINDOW_MAX_ITEMS || c.cursor.window.done != n {return false}
	s.text[0] = '['
	pos := 1
	for i in 0 ..< n {
		item := window_cache_item(c, i)
		if len(item) == 0 || !fc.window_committed(&c.cursor.window, i) {return false}
		need := int(window_escaped_len(item)) + int(i > 0) + 1 // item, separator and closing bracket
		if need > len(s.text) - pos {return false}
		if i > 0 {
			s.text[pos] = ','
			pos += 1
		}
		s.text[pos] = '"'
		pos += 1
		for b in item {
			if b == '"' || b == 92 {
				s.text[pos], s.text[pos + 1] = 92, b
				pos += 2
			} else if b < 32 {
				s.text[pos], s.text[pos + 1] = 92, 'u'
				s.text[pos + 2], s.text[pos + 3] = '0', '0'
				s.text[pos + 4], s.text[pos + 5] = hex[b >> 4], hex[b & 15]
				pos += 6
			} else {
				s.text[pos] = b
				pos += 1
			}
		}
		s.text[pos] = '"'
		pos += 1
	}
	s.text[pos] = ']'
	pos += 1
	if u32(pos) != c.cursor.window.bytes {return false}
	s.input = result_ref(s.text[:pos])
	return true
}

// Stops the cursor with the cause of the terminal, drops every live index and
// freezes the head. Revoked indices are dropped and never refilled.
@(private)
window_freeze :: proc(s: ^Workspace, c: ^Window_Cache, r: ^Record, cause: Cause, decisive := Key{}) {
	if c.opened {
		w := &c.cursor.window
		if w.phase == .Running {
			if stop := window_stop_of(cause); stop != .None {fc.window_stop(w, stop)}
		}
		if w.phase == .Stopped {
			for i in 0 ..< fc.MAX_CONCURRENCY {
				if w.slots[i].busy {fc.window_start_refused(w, u32(i), w.slots[i].ticket, w.stop)}
			}
		}
	}
	freeze(s, r, cause, decisive)
}

@(private)
Window_Reserve :: enum u8 {Issued, Idle, Step_Limit, Invalid}

// Source, worker or join. Every debit raises used by one and only here.
@(private)
window_reserve :: proc(s: ^Workspace, c: ^Window_Cache, shape: fc.Window_Shape, r: ^Record, identity: Identity) -> Window_Reserve {
	t: fc.Ticket
	if !c.opened {
		if !s.scheduler.has_ready || s.scheduler.live_n != 0 || s.scheduler.has_wave {return .Idle}
		if !fc.window_room(s.scheduler.used, s.header.limit, shape.count) {return .Step_Limit}
		issued: bool
		t, issued = fc.sched_issue(&s.scheduler)
		if !issued {return .Invalid}
	} else {
		w := &c.cursor.window
		if w.phase != .Running {return .Invalid}
		if w.joined {return .Idle}
		if fc.window_join_ready(w) {
			t = fc.Ticket{run_id = w.run_id, serial = c.cursor.used + 1, step = w.join, wave = w.id}
			if window_apply(&c.cursor, w.run_id, Window_Event{op = .Claim, ticket = t}) != .Applied {return .Invalid}
			s.scheduler.used = c.cursor.used
			if !window_join_array(s, c, w.n) {return .Invalid}
		} else {
			if w.live >= w.c || w.next >= w.n {return .Idle}
			slot: u32
			for slot < w.c && w.slots[slot].busy {slot += 1}
			if slot >= w.c {return .Idle}
			t = fc.Ticket{run_id = w.run_id, serial = c.cursor.used + 1, step = w.worker, wave = w.id, item = w.next}
			if window_apply(&c.cursor, w.run_id, Window_Event{op = .Issue, ticket = t, slot = slot}) != .Applied {return .Invalid}
			s.scheduler.used = c.cursor.used
		}
	}
	if s.active_n >= len(s.active) {return .Invalid}
	s.highest_attempt += 1
	key := Key{identity, t, s.highest_attempt}
	s.active[s.active_n] = {key = key, reservation_revision = r.revision}
	s.active_n += 1
	r.issued[0] = key
	r.issued_count = 1
	return .Issued
}

@(private)
window_check :: proc(s: ^Workspace, plan: ^fc.Plan, c: Command, replay: bool) -> (index: int, status: Status) {
	// Only a watch window admits metadata and replacement. The selected
	// cursor must still agree with the active entries in window_propose.
	watch_keyed := s.header.watch == .Window && (c.op == .Watch_Meta || c.op == .Replace_Reserve)
	if (!watch_keyed && u8(c.op) > u8(Operation.Recover)) || u8(c.outcome) > u8(Outcome.Lost) ||
	   (u8(c.reason) > u8(Stop_Reason.Exhausted) && (s.header.watch == .Off || c.reason != .Watch_Budget)) {return 0, .Invalid}
	if (c.op == .Stop) != (c.reason != .None) || (c.op == .Complete) != (c.outcome != .None) ||
	   (c.reason == .Exhausted && (!replay || s.revision != MAX_REVISION - 1)) {return 0, .Invalid}
	if c.op == .Dispatch || c.op == .Progress || c.op == .Complete || watch_keyed {
		want := Active_Phase.Reserved if c.op == .Dispatch else Active_Phase.Dispatched
		i, ok := window_slot(s, c.key, want)
		if !ok {return 0, .Stale}
		kind := fc.plan_node_kind(plan, c.key.ticket.step)
		if watch_keyed && (kind != .Agent || len(c.payload) != 0) {return 0, .Invalid}
		if c.op == .Complete && c.outcome == .Success && kind == .Fail {return 0, .Invalid}
		if len(c.payload) != 0 && (c.outcome != .Success || kind != .Agent) {return 0, .Invalid}
		return i, .Prepared
	}
	if c.key != (Key{}) || len(c.payload) != 0 {return 0, .Invalid}
	return 0, .Prepared
}

// One completion. Worker success goes through window_settle with the actual
// escaped length. Excess bytes fail the wave without partial output.
@(private)
window_complete :: proc(s: ^Workspace, c: ^Window_Cache, env: Window_Env, shape: fc.Window_Shape, r: ^Record, index: int, data: []u8) -> bool {
	plan := env.plan
	key := r.event.key
	t := key.ticket
	outcome := r.event.outcome
	in_wave := c.opened && t.wave != 0 && t.wave == c.cursor.window.id
	worker := in_wave && t.step == shape.worker
	join := in_wave && t.step == shape.join
	source := !c.opened && t.wave == 0 && t.step == shape.step
	if !worker && !join && !source {return false}
	if int(s.input.size) > len(s.text) {return false}

	text: string
	if outcome == .Success {
		#partial switch fc.plan_node_kind(plan, t.step) {
		case .Agent:
			if fc.text_valid(data) {text = string(data)}
			else {outcome = .Failed}
		case: return false // no window run holds a command or gated step
		case .Fail: outcome = .Failed
		case .Literal: text = fc.plan_literal(plan, t.step)
		case .Pass:
			if worker {
				item, read := fc.window_view_item(env.view, shape.step, t.item)
				if read != .Ok {return false}
				text = item
			} else {
				text = string(s.text[:s.input.size])
			}
		}
		r.event.outcome = outcome
	}
	if outcome == .Lost {
		window_freeze(s, c, r, .Ambiguous, key)
		return true
	}
	slot: u32
	if worker {
		found: bool
		slot, found = window_cursor_slot(&c.cursor.window, t)
		if !found || c.cursor.window.phase != .Running {return false}
	}
	if outcome != .Success {
		cause: Cause
		switch outcome {
		case .Failed: cause = .Failed
		case .Internal: cause = .Internal
		case .Out_Of_Memory: cause = .Out_Of_Memory
		case .Timeout: cause = .Timeout
		case .Cancelled: cause = .Cancelled
		case .Lost, .Success, .None: return false
		}
		if worker {
			// The first cause stays. The drained receipt frees the slot and
			// the failed index is dropped, never committed.
			if window_apply(&c.cursor, t.run_id, Window_Event{op = .Stop, cause = window_stop_of(cause)}) != .Applied {return false}
			if window_apply(&c.cursor, t.run_id, Window_Event{op = .Settle, ticket = t, slot = slot}) != .Applied {return false}
		}
		if !fc.sched_settle_fail(&s.scheduler, t, scheduler_cause(cause)) {return false}
		close_entry(s, r, index, .Failure, {}, cause)
		window_freeze(s, c, r, cause, key)
		return true
	}

	bytes := transmute([]u8)text
	if len(bytes) == 0 || len(bytes) > fc.MAX_JOINED_BYTES {return false}
	ref := result_ref(bytes)
	if ref.hash == ([32]u8{}) {return false}
	switch {
	case worker:
		if len(bytes) > fc.MAX_TEXT_BYTES || t.item >= shape.count {return false}
		commit := Window_Event{op = .Settle, ticket = t, slot = slot, ok = true, escaped = window_escaped_len(bytes)}
		if window_apply(&c.cursor, t.run_id, commit) != .Applied {return false}
		if c.cursor.window.phase != .Running {
			// The escaped array would pass the ceiling. The wave fails whole.
			if !fc.sched_settle_fail(&s.scheduler, t, .Failed) {return false}
			// The event stays Complete/Success so replay must validate the reply.
			// Only an agent reply keeps its ref, as input evidence of the size
			// decision. It is never a consumable result.
			evidence := ref if fc.plan_node_kind(plan, t.step) == .Agent else Ref{}
			close_entry(s, r, index, .Failure, evidence, .Failed)
			window_freeze(s, c, r, .Failed, key)
			return true
		}
		close_entry(s, r, index, .Success, ref)
		return window_cache_store(c, t.item, bytes, ref)
	case join:
		if !c.cursor.window.joined {return false}
		r.has_route = true
		r.route = fc.plan_route(plan, t.step, bytes)
		if r.route.kind != .Sink || !fc.sched_settle_success(&s.scheduler, t, r.route) {return false}
		close_entry(s, r, index, .Success, ref)
		copy(s.text[:], bytes)
		s.input = ref
		if !fc.window_close(&c.cursor.window) {return false}
		freeze(s, r, .Succeeded, key)
		return true
	case:
		route := fc.plan_route(plan, t.step, bytes)
		if route.kind != .Fanout || route.worker != shape.worker || route.join != shape.join || route.c != shape.capacity {return false}
		// The count comes from the view. The plan route carries none.
		route.n = shape.count
		r.has_route = true
		r.route = route
		close_entry(s, r, index, .Success, ref)
		s.scheduler.live, s.scheduler.live_n, s.scheduler.has_ready = {}, 0, false
		s.source_step = t.step
		s.input = {}
		c.cursor = window_cursor_init(t.serial, s.scheduler.used, s.header.limit)
		open := Window_Event{op = .Open, n = route.n, c = route.c, worker = route.worker, join = route.join}
		if window_apply(&c.cursor, s.header.identity.run_id, open) != .Applied {return false}
		c.opened = true
		c.source_step = t.step
		return true
	}
	return false
}

@(private)
window_propose :: proc(
	current: ^Workspace, cc: ^Window_Cache, env: Window_Env, expected: Identity, revision: u64,
	sample: Sample, command: Command, scratch: ^Workspace, sc: ^Window_Cache, replay: bool,
) -> (out: Decision) {
	plan := env.plan
	if current == nil || scratch == nil || scratch == current || cc == nil || sc == nil || sc == cc ||
	   plan == nil || !plan.admitted || current.header.watch == .Normal ||
	   current.revision == 0 || current.revision > MAX_REVISION {return {}}
	shape, shaped := window_shape(env)
	if !shaped {return {}}
	if current.header.identity != expected {return {status = .Rejected_Identity}}
	if revision != current.revision {return {status = .Rejected_Revision}}
	if current.terminal.cause != .None {return {status = .Frozen}}
	if revision >= MAX_REVISION || current.highest_attempt > 2 * (revision - 1) {return {}}
	if len(cc.data) != WINDOW_CACHE_BYTES || len(sc.data) != WINDOW_CACHE_BYTES || !window_sync_ok(current, cc) {return {}}
	i, status := window_check(current, plan, command, replay)
	if status != .Prepared {return {status = status}}
	tick := sample
	tick.cancel = tick.cancel || command.reason == .Cancel
	lost := command.reason == .Clock_Lost
	entries := current.active[:current.active_n]
	guard := decide_priority(current.header, current.last_ms, entries, tick, lost, command.op == .Recover)
	if guard.priority == .Proceed {
		if command.op == .Poll || (command.op == .Recover && len(entries) == 0) ||
		   (command.op == .Progress && tick.now_ms <= entries[i].last_progress_ms) {
			return {status = .Idle}
		}
	}
	r := Record{identity = expected, expected = revision, revision = revision + 1, now_ms = tick.now_ms, event = command.event}
	s := scratch
	s^ = current^
	copied := window_cache_copy(sc, cc)
	defer if out.status != .Prepared {
		scratch.revision = 0
		window_cache_clear(sc)
	}
	if !copied {return {}}
	switch guard.priority {
	case .Cancelled:
		r.event = {op = .Stop, reason = .Cancel}
		window_freeze(s, sc, &r, .Cancelled)
	case .Timeout:
		r.event = {op = .Poll}
		if lost {
			r.now_ms = current.last_ms
			r.event = {op = .Stop, reason = .Clock_Lost}
		}
		window_freeze(s, sc, &r, .Timeout)
	case .Stalled:
		r.event = {op = .Poll}
		window_freeze(s, sc, &r, .Stalled, guard.decisive)
	case .Ambiguous: window_freeze(s, sc, &r, .Ambiguous)
	case .Proceed:
		switch command.op {
		case .Reserve:
			switch window_reserve(s, sc, shape, &r, expected) {
			case .Issued:
			case .Step_Limit: window_freeze(s, sc, &r, .Step_Limit)
			case .Idle: return {status = .Idle}
			case .Invalid: return {}
			}
		case .Recover:
			if revision < MAX_REVISION - 1 {
				next, high, ok := replacement_wave(entries, revision, s.highest_attempt)
				if !ok {return {}}
				s.active, s.highest_attempt = next, high
				r.issued_count = u32(s.active_n)
				for e, j in next[:s.active_n] {r.issued[j] = e.key}
			}
		case .Replace_Reserve:
			old := s.active[i]
			if revision >= MAX_REVISION - 1 || s.receipts[old.key.ticket.serial-1].disposition != .Absent {
				return {status = .Stale}
			}
			s.highest_attempt += 1
			key := Key{expected, old.key.ticket, s.highest_attempt}
			entry := Active{key = key, reservation_revision = r.revision}
			if sc.opened && key.ticket.wave == sc.cursor.window.id && key.ticket.step == shape.worker {
				entry.retained_dispatch_revision = old.dispatch_revision
			}
			s.active[i] = entry
			r.issued[0], r.issued_count = key, 1
		case .Dispatch:
			retained := s.active[i].retained_dispatch_revision != 0
			s.active[i].retained_dispatch_revision = 0
			s.active[i].phase = .Dispatched
			s.active[i].dispatch_revision = r.revision
			s.active[i].last_progress_ms = tick.now_ms
			t := s.active[i].key.ticket
			if sc.opened && t.wave != 0 && t.step == shape.worker {
				slot, found := window_cursor_slot(&sc.cursor.window, t)
				if !found {return {}}
				if retained {
					if !sc.cursor.window.slots[slot].started {return {}}
				} else if window_apply(&sc.cursor, t.run_id, Window_Event{op = .Dispatch, ticket = t, slot = slot}) != .Applied {
					return {}
				}
			}
		case .Progress: s.active[i].last_progress_ms = tick.now_ms
		case .Watch_Meta: // metadata advances the journal only
		case .Park, .Answer_True, .Answer_False, .Reconcile, .Loss, .Prompt_Reject, .Prompt_Retry:
			return {} // refused by window_check
		case .Complete:
			if !window_complete(s, sc, env, shape, &r, i, command.payload) {return {}}
		case .Stop:
			switch command.reason {
			case .Internal: window_freeze(s, sc, &r, .Internal)
			case .Out_Of_Memory: window_freeze(s, sc, &r, .Out_Of_Memory)
			case .Exhausted: window_freeze(s, sc, &r, .Exhausted)
			case .Watch_Budget: window_freeze(s, sc, &r, .Step_Limit)
			case .None, .Cancel, .Clock_Lost: return {}
			}
		case .Poll: return {status = .Idle}
		}
	}
	if r.revision == MAX_REVISION && s.terminal.cause == .None {
		s^ = current^
		if !window_cache_copy(sc, cc) {return {}}
		r = {identity = expected, expected = revision, revision = MAX_REVISION, now_ms = tick.now_ms,
		     event = {op = .Stop, reason = .Exhausted}}
		window_freeze(s, sc, &r, .Exhausted)
	}
	window_sync_live(s)
	// A running successor must again be one consistent state.
	if s.terminal.cause == .None && !window_sync_ok(s, sc) {return {}}
	s.revision = r.revision
	s.last_ms = max(current.last_ms, r.now_ms)
	return {status = .Prepared, record = r}
}

// Proposes the next record from a head. The caller keeps head, cache, scratch
// and scratch cache disjoint and the plan and view immutable. Only a definite
// matching durable commit permits swapping both pairs.
window_prepare :: proc(
	current: ^Workspace, cc: ^Window_Cache, env: Window_Env, expected: Identity, revision: u64,
	sample: Sample, command: Command, scratch: ^Workspace, sc: ^Window_Cache,
) -> Decision {
	return window_propose(current, cc, env, expected, revision, sample, command, scratch, sc, false)
}

// Proves one stored or proposed record against the head. The payload is the
// staged agent output of a worker or agent success and empty otherwise. On any
// verdict except Ok the scratch pair is revoked and the head is untouched.
window_apply_record :: proc(current: ^Workspace, cc: ^Window_Cache, env: Window_Env, record: Record, payload: []u8, scratch: ^Workspace, sc: ^Window_Cache) -> Window_Verdict {
	d := window_propose(current, cc, env, record.identity, record.expected, {now_ms = record.now_ms}, Command{event = record.event, payload = payload}, scratch, sc, true)
	if d.status == .Prepared && d.record == record {return .Ok}
	if scratch != nil && scratch != current {scratch.revision = 0}
	if sc != nil && sc != cc {window_cache_clear(sc)}
	switch d.status {
	case .Prepared: return .Mismatch
	case .Rejected_Identity: return .Identity
	case .Rejected_Revision, .Stale: return .Stale
	case .Frozen: return .Frozen
	case .Invalid, .Idle:
		if current != nil && current.revision >= MAX_REVISION {return .Limit}
		return .Invalid
	}
	return .Invalid
}

// Folds the selected prefix into a head and its cache. Both workspaces and both
// caches are unpublished scratch. On failure all four are revoked. The caller
// supplies the same immutable plan and view as the live run. The returned cache
// is the one paired with the returned head. No launch right is minted here.
window_replay_prefix :: proc(
	a, b: ^Workspace, ca, cb: ^Window_Cache, env: Window_Env, header: Header, expected: Identity,
	expected_revision: u64, read: Read_Record, ctx: rawptr,
) -> (head: ^Workspace, cache: ^Window_Cache, ok: bool) {
	if a == nil || b == nil || a == b || ca == nil || cb == nil || ca == cb {return nil, nil, false}
	defer if !ok {
		a.revision = 0
		b.revision = 0
		window_cache_clear(ca)
		window_cache_clear(cb)
	}
	if header.identity != expected || expected_revision < 1 || expected_revision > MAX_REVISION || read == nil ||
	   len(ca.data) != WINDOW_CACHE_BYTES || len(cb.data) != WINDOW_CACHE_BYTES {return nil, nil, false}
	if _, shaped := window_shape(env); !shaped || !create(a, env.plan, header) {return nil, nil, false}
	window_cache_clear(ca)
	window_cache_clear(cb)
	cur, scr, cur_cache, scr_cache := a, b, ca, cb
	for cur.revision < expected_revision {
		r, bytes, status := read(ctx)
		if status != .Next || window_apply_record(cur, cur_cache, env, r, bytes, scr, scr_cache) != .Ok {return nil, nil, false}
		cur, scr = scr, cur
		cur_cache, scr_cache = scr_cache, cur_cache
	}
	_, extra, end := read(ctx)
	if end != .End || len(extra) != 0 {return nil, nil, false}
	scr.revision = 0
	window_cache_clear(scr_cache)
	return cur, cur_cache, true
}

// The input of a reserved attempt for the driver, a worker operand from the view
// or the retained text. It borrows the head or the view and conveys no right.
window_reservation_input :: proc(s: ^Workspace, c: ^Window_Cache, env: Window_Env, key: Key) -> (kind: fc.Node_Kind, input: string, ok: bool) {
	if s == nil || c == nil || s.revision == 0 || s.terminal.cause != .None || s.input.size > len(s.text) {return {}, "", false}
	shape, shaped := window_shape(env)
	if !shaped || len(c.data) != WINDOW_CACHE_BYTES || !window_sync_ok(s, c) {return {}, "", false}
	if _, live := window_slot(s, key, .Reserved); !live {return {}, "", false}
	t := key.ticket
	kind = fc.plan_node_kind(env.plan, t.step)
	if c.opened && t.wave != 0 && t.step == shape.worker {
		text, read := fc.window_view_item(env.view, shape.step, t.item)
		if read != .Ok || t.wave != c.cursor.window.id {return {}, "", false}
		return kind, text, true
	}
	return kind, string(s.text[:s.input.size]), true
}

// The restart decision of a replayed head. A source that has not completed is
// reported as Open_Window, meaning the ordinary source attempt decides.
window_head_next :: proc(c: ^Window_Cache) -> Window_Next {
	if c == nil {return .Stopped}
	return window_next(&c.cursor)
}
