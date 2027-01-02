package flowcore

// Single-writer scheduler (design.md "Single-writer transition contract"). It
// mirrors `schedStep` of proofs/Flowrun.lean one case at a time. Pure code: no
// IO, no allocation, no clock. The coordinator orders every call. A worker
// never touches a Sched.
//
// Widths: used and limit are u32 with limit <= 256, so `used + 1` never wraps.
// Every guard is `used <= limit` and a subtraction `limit - used`, as in
// canOpenBatchU32_iff and u32_issue_no_wrap.

Phase :: enum u8 {
	Running,
	Terminal,
}

Term :: enum u8 {
	None,
	Succeeded,
	Failed,
	Step_Limit,
	Timeout,
	Cancelled,
	Internal,
	Out_Of_Memory,
}

Item :: enum u8 {
	Pending,
	Live,
	Done,
}

Ticket :: struct {
	run_id: u64,
	serial: u32, // `used` after the increment
	step:   u32,
	wave:   u32, // zero for ordinary work, else the serial of the triggering source
	item:   u32, // zero-based input index inside a wave
}

Wave :: struct {
	id, worker, join, n, c: u32,
	batch_start, batch_end: u32,
	batch_open:             bool,
	status:                 [MAX_ITEMS]Item,
	dynamic_items:          bool, // linear dynamic waves never use batch_* or status
	next, done:             u32, // linear waves (dynamic or refilling static)
	dependencies, has_losses: bool,
	failure_policy: Failure_Policy,
	pending: u32,
	accepted, lost: Branch_Bits,
}

Sched :: struct {
	admitted:  bool,
	run_id:    u64,
	limit:     u32,
	used:      u32,
	phase:     Phase,
	cause:     Term,
	has_ready: bool,
	ready:     u32,
	has_wave:  bool,
	wave:      Wave,
	live:      [MAX_CONCURRENCY]Ticket,
	live_n:    u32,
	joins:     u32, // joins made ready; never more than one per wave
	has_final: bool,
	refill_static: bool, // selected at creation by the static watch journal
	dependencies: Dependency_History,
}

// Admission requires a plan that passed plan_compile, a nonzero caller run ID
// and 1 <= limit <= 256. A refused init yields a scheduler that issues nothing.
sched_init :: proc(plan: ^Plan, run_id: u64, limit: u32) -> (s: Sched, ok: bool) {
	if plan == nil || !plan.admitted || run_id == 0 || limit < 1 || limit > MAX_BUDGET {
		return Sched{}, false
	}
	s = Sched {
		admitted  = true,
		run_id    = run_id,
		limit     = limit,
		phase     = .Running,
		has_ready = true,
		ready     = plan.entry,
	}
	return s, true
}

sched_terminal :: proc "contextless" (s: ^Sched) -> bool {
	return s.phase == .Terminal
}

sched_clear_live :: proc "contextless" (s: ^Sched) {
	s.live_n = 0
	s.live = [MAX_CONCURRENCY]Ticket{}
}

@(private)
finish :: proc "contextless" (s: ^Sched, cause: Term) {
	if s.has_wave && s.wave.dependencies {
		for &row in dependency_rows(s, s.wave.id) {
			if row.status == .Pending || row.status == .Live {row.status = .Cancelled}
		}
	}
	s.phase = .Terminal
	s.cause = cause
	s.has_ready = false
	s.has_wave = false
	sched_clear_live(s)
}

// True only for a ticket equal in every field to a live one.
sched_is_live :: proc "contextless" (s: ^Sched, t: Ticket) -> bool {
	for k in 0 ..< s.live_n {
		if s.live[k] == t {
			return true
		}
	}
	return false
}

sched_remove_live :: proc "contextless" (s: ^Sched, t: Ticket) {
	for k in 0 ..< s.live_n {
		if s.live[k] == t {
			s.live[k] = s.live[s.live_n - 1]
			s.live[s.live_n - 1] = Ticket{}
			s.live_n -= 1
			return
		}
	}
}

sched_add_live :: proc "contextless" (s: ^Sched, t: Ticket) {
	s.live[s.live_n] = t
	s.live_n += 1
}

@(private)
lowest_pending :: proc "contextless" (w: ^Wave) -> (idx: u32, ok: bool) {
	for i in w.batch_start ..< w.batch_end {
		if w.status[i] == .Pending {
			return i, true
		}
	}
	return 0, false
}

@(private)
all_done :: proc "contextless" (w: ^Wave) -> bool {
	for i in w.batch_start ..< w.batch_end {
		if w.status[i] != .Done {
			return false
		}
	}
	return true
}

// Issue the next piece of work, if any. Each success consumes one unit and
// creates one fresh ticket. A refusal changes nothing, except that a budget
// that cannot fund the work stops the run with step_limit before any of it.
sched_issue :: proc "contextless" (s: ^Sched) -> (t: Ticket, ok: bool) {
	if s.phase != .Running || !s.admitted {
		return {}, false
	}
	if !s.has_wave {
		if !s.has_ready || s.live_n != 0 {
			return {}, false
		}
		if s.used <= s.limit && s.limit - s.used >= 1 {
			s.used += 1
			t = Ticket{run_id = s.run_id, serial = s.used, step = s.ready}
			s.has_ready = false
			sched_add_live(s, t)
			return t, true
		}
		finish(s, .Step_Limit)
		return {}, false
	}
	w := &s.wave
	if w.dependencies {return dependency_issue(s)}
	if w.dynamic_items {return dynamic_issue(s)}
	if s.refill_static {return static_refill_issue(s)}
	if w.batch_open {
		idx, found := lowest_pending(w)
		if !found {
			return {}, false
		}
		if s.live_n < w.c && s.used < s.limit {
			s.used += 1
			t = Ticket{run_id = s.run_id, serial = s.used, step = w.worker, wave = w.id, item = idx}
			w.status[idx] = .Live
			sched_add_live(s, t)
			return t, true
		}
		return {}, false
	}
	if s.live_n == 0 && w.batch_start < w.n {
		b := min(w.c, w.n - w.batch_start)
		if s.used <= s.limit && b <= s.limit - s.used {
			idx := w.batch_start
			s.used += 1
			t = Ticket{run_id = s.run_id, serial = s.used, step = w.worker, wave = w.id, item = idx}
			w.batch_end = w.batch_start + b
			w.batch_open = true
			w.status[idx] = .Live
			sched_add_live(s, t)
			return t, true
		}
		finish(s, .Step_Limit)
	}
	return {}, false
}

// Accept a success for exactly one live ticket. Returns false and changes
// nothing for any other ticket, any terminal state and any wrong run.
sched_settle_success :: proc "contextless" (s: ^Sched, t: Ticket, r: Route) -> bool {
	if s.phase != .Running || !sched_is_live(s, t) {
		return false
	}
	if !s.has_wave {
		switch r.kind {
		case .Sink:
			finish(s, .Succeeded)
			s.has_final = true
		case .Local:
			sched_clear_live(s)
			s.has_ready, s.ready = true, r.next
		case .Fanout:
			if r.c >= 1 && r.c <= MAX_CONCURRENCY && r.c <= r.n && r.n <= MAX_ITEMS {
				sched_clear_live(s)
				s.has_ready = false
				s.has_wave = true
				s.wave = Wave{id = t.serial, worker = r.worker, join = r.join, n = r.n, c = r.c}
			} else {
				finish(s, .Internal)
			}
		}
		return true
	}
	w := &s.wave
	if w.dependencies {return dependency_success(s, t)}
	if w.dynamic_items || s.refill_static {dynamic_settled(s, t); return true}
	sched_remove_live(s, t)
	w.status[t.item] = .Done
	if all_done(w) {
		if w.batch_end == w.n {
			sched_clear_live(s)
			s.has_ready, s.ready = true, w.join
			s.has_wave = false
			s.joins += 1
		} else {
			w.batch_start = w.batch_end
			w.batch_open = false
			sched_clear_live(s)
		}
	}
	return true
}

// Terminal failure for exactly one live ticket. `succeeded` is not a failure.
sched_settle_fail :: proc "contextless" (s: ^Sched, t: Ticket, cause: Term) -> bool {
	if s.phase != .Running || !sched_is_live(s, t) {
		return false
	}
	c := cause
	if c == .Succeeded || c == .None {
		c = .Failed
	}
	finish(s, c)
	return true
}

// Explicit stop while running latches the cause and revokes every live ticket.
// Inert once terminal.
sched_stop :: proc "contextless" (s: ^Sched, cause: Term) {
	if s.phase != .Running {
		return
	}
	c := cause
	if c == .Succeeded || c == .None {
		c = .Cancelled
	}
	finish(s, c)
}

term_code :: proc "contextless" (c: Term) -> Code {
	switch c {
	case .None, .Succeeded: return .None
	case .Failed:           return .Failed
	case .Step_Limit:       return .Step_Limit
	case .Timeout:          return .Timeout
	case .Cancelled:        return .Cancelled
	case .Internal:         return .Internal
	case .Out_Of_Memory:    return .Out_Of_Memory
	}
	return .Internal
}

// Positive remaining time under the two subtraction guards of
// remainingU64_spec: clock regression and expiry both yield no time, and
// nothing is added to a timestamp, so a maximal clock cannot wrap.
remaining_ms :: proc "contextless" (start, now, budget: u64) -> (rem: u64, ok: bool) {
	if budget < 1 || budget > MAX_DEADLINE_MS || now < start {
		return 0, false
	}
	elapsed := now - start
	if elapsed >= budget {
		return 0, false
	}
	return budget - elapsed, true
}
