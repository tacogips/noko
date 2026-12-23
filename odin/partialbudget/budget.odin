// One local deadline and attempt budget (RC5). Pure value transitions shared by
// the host coordinator and model replay. No storage, clock, process, transport
// or provider imports. All times are unsigned milliseconds.
//
// A value grants at most one transport call per committed Dispatch. Only a
// joined whole-request negative receipt with no applied part can queue another
// attempt. Unknown effects never queue, launch or publish.
package partialbudget

MAX_LIMIT :: u32(8)
// The fixed offline operation records this many ordered local parts.
PARTS :: u8(2)

Sample :: struct {
	wall_ms, mono_ms, epoch: u64,
	ok:                      bool,
}

Phase :: enum u8 {Empty, Queued, Dispatched, Closed}

Effect :: enum u8 {Not_Dispatched, Pending, Not_Applied, Applied, Unknown}

// Why work stopped. This is separate from effect knowledge.
Stop :: enum u8 {
	None,
	Cancelled,
	Expired,
	Clock_Regressed,
	Clock_Lost,
	Epoch_Changed,
	Cancel_Source_Lost,
	Attempts_Exhausted,
	Delay_Does_Not_Fit,
	Bad_Retry_After,
	Rejected,
}

// What one call reported. The two Untouched kinds are definitive whole-request
// negative receipts. Every other failure leaves the effect unknown.
Kind :: enum u8 {
	None,
	Success,
	Untouched_Transient,
	Untouched_Permanent,
	Disconnected,
	Unreadable,
	Ambiguous,
}

Retry_After :: enum u8 {Absent, Value, Malformed}

Op :: enum u8 {Admit, Check, Dispatch, Observe, Join, Reopen}

Result :: enum u8 {Ok, Invalid, Stale, Ignored, Stopped, Waiting}

// One input. Each operation reads only the fields named for it.
Event :: struct {
	op:                  Op,
	at:                  Sample,
	cancelled:           bool,
	generation:          u64,
	ordinal:             u32,
	// Admit.
	limit:               u32,
	budget_ms:           u64,
	parent_ms:           u64,
	max_budget_ms:       u64,
	backoff_ms:          u64,
	max_retry_after_ms:  u64,
	// Observe.
	kind:                Kind,
	applied:             u8,
	retry:               Retry_After,
	retry_after_ms:      u64,
	// Join.
	cleanup_ok:          bool,
	// Reopen.
	history_continuous:  bool,
	cancel_continuous:   bool,
}

State :: struct {
	phase:              Phase,
	effect:             Effect,
	stop:               Stop,
	limit:              u32,
	spent:              u32,
	ticket:             u32, // queued ordinal, zero when none
	generation:         u64,
	epoch:              u64,
	budget_ms:          u64,
	start_wall_ms:      u64,
	start_mono_ms:      u64,
	expiry_wall_ms:     u64,
	last_wall_ms:       u64,
	last_mono_ms:       u64,
	debit_ms:           u64, // never decreases
	backoff_ms:         u64,
	max_retry_after_ms: u64,
	due_mono_ms:        u64,
	seen:               Kind,
	seen_applied:       u8,
	seen_retry:         Retry_After,
	seen_retry_ms:      u64,
	seen_mono_ms:       u64,
	conflicted:         bool,
	applied:            u8, // latched applied prefix
	joined:             bool,
	accepted:           bool,
}

// The complete retry predicate. proofs/PartialBudget.lean mirrors it.
Retry_Facts :: struct {
	stopped, joined, not_applied:    bool,
	applied:                         u8,
	spent, limit:                    u32,
	delay_ms, remaining_ms:          u64,
}

retry_allowed :: proc "contextless" (f: Retry_Facts) -> bool {
	return !f.stopped && f.joined && f.not_applied && f.applied == 0 &&
		f.spent < f.limit && f.delay_ms < f.remaining_ms
}

// Unspent time. Equality with the budget or the wall expiry leaves nothing.
remaining_ms :: proc "contextless" (s: State) -> u64 {
	if s.debit_ms >= s.budget_ms || s.last_wall_ms >= s.expiry_wall_ms {
		return 0
	}
	return min(s.budget_ms - s.debit_ms, s.expiry_wall_ms - s.last_wall_ms)
}

// Time still to wait before the queued ticket is due.
residual_ms :: proc "contextless" (s: State) -> u64 {
	if s.phase != .Queued || s.due_mono_ms <= s.last_mono_ms {
		return 0
	}
	return s.due_mono_ms - s.last_mono_ms
}

// The first stop cause is sticky and invalidates any queued ticket.
@(private)
latch :: proc "contextless" (s: ^State, cause: Stop) {
	if s.stop != .None {
		return
	}
	s.stop = cause
	s.ticket = 0
	if s.phase == .Queued {
		s.phase = .Closed
	}
}

// Boundary check. Cancellation first, then sample validity, then expiry.
@(private)
observe_live :: proc "contextless" (s: ^State, e: Event) {
	if s.stop != .None || s.phase == .Closed {
		return
	}
	switch {
	case e.cancelled:
		latch(s, .Cancelled)
	case !e.at.ok:
		latch(s, .Clock_Lost)
	case e.at.epoch != s.epoch:
		latch(s, .Epoch_Changed)
	case e.at.mono_ms < s.last_mono_ms || e.at.wall_ms < s.last_wall_ms:
		latch(s, .Clock_Regressed)
	case:
		// Order was checked above, so neither subtraction can wrap.
		s.last_mono_ms = e.at.mono_ms
		s.last_wall_ms = e.at.wall_ms
		s.debit_ms = max(s.debit_ms, e.at.mono_ms - s.start_mono_ms, e.at.wall_ms - s.start_wall_ms)
		if s.debit_ms >= s.budget_ms || e.at.wall_ms >= s.expiry_wall_ms {
			latch(s, .Expired)
		} else if residual := residual_ms(s^); residual > 0 && residual >= remaining_ms(s^) {
			// A wall advance can eat the room a scheduled delay had.
			latch(s, .Delay_Does_Not_Fit)
		}
	}
}

@(private)
admit :: proc "contextless" (e: Event) -> (State, Result) {
	if e.cancelled || !e.at.ok || e.generation == 0 || e.limit == 0 || e.limit > MAX_LIMIT ||
	   e.budget_ms == 0 || e.parent_ms == 0 || e.max_budget_ms == 0 ||
	   e.backoff_ms > e.max_budget_ms || e.max_retry_after_ms > e.max_budget_ms {
		return {}, .Invalid
	}
	budget := min(e.budget_ms, e.parent_ms, e.max_budget_ms)
	if e.at.wall_ms > max(u64) - budget || e.at.mono_ms > max(u64) - budget {
		return {}, .Invalid
	}
	return State{
		phase = .Queued,
		limit = e.limit,
		ticket = 1,
		generation = e.generation,
		epoch = e.at.epoch,
		budget_ms = budget,
		start_wall_ms = e.at.wall_ms,
		start_mono_ms = e.at.mono_ms,
		expiry_wall_ms = e.at.wall_ms + budget,
		last_wall_ms = e.at.wall_ms,
		last_mono_ms = e.at.mono_ms,
		backoff_ms = e.backoff_ms,
		max_retry_after_ms = e.max_retry_after_ms,
		due_mono_ms = e.at.mono_ms,
		joined = true,
	}, .Ok
}

// Settle a physically joined call. Unknown is the default.
@(private)
settle :: proc "contextless" (s: ^State) {
	s.joined = true
	s.phase = .Closed
	if s.conflicted {
		s.effect = .Unknown
		return
	}
	switch s.seen {
	case .Success:
		if s.applied != PARTS || s.seen_applied != PARTS {
			s.effect = .Unknown
			return
		}
		s.effect = .Applied
		s.accepted = s.stop == .None
	case .Untouched_Transient, .Untouched_Permanent:
		if s.applied != 0 {
			s.effect = .Unknown
			return
		}
		s.effect = .Not_Applied
		if s.stop != .None {
			return
		}
		if s.seen == .Untouched_Permanent {
			latch(s, .Rejected)
			return
		}
		if s.spent >= s.limit {
			latch(s, .Attempts_Exhausted)
			return
		}
		if s.seen_retry == .Malformed ||
		   (s.seen_retry == .Value && s.seen_retry_ms > s.max_retry_after_ms) {
			latch(s, .Bad_Retry_After)
			return
		}
		delay := s.backoff_ms
		if s.seen_retry == .Value {
			delay = max(delay, s.seen_retry_ms)
		}
		due := s.seen_mono_ms > max(u64) - delay ? max(u64) : s.seen_mono_ms + delay
		residual := due > s.last_mono_ms ? due - s.last_mono_ms : 0
		if !retry_allowed({
			stopped = s.stop != .None, joined = s.joined, not_applied = true, applied = s.applied,
			spent = s.spent, limit = s.limit, delay_ms = residual, remaining_ms = remaining_ms(s^),
		}) {
			latch(s, .Delay_Does_Not_Fit)
			return
		}
		s.phase = .Queued
		s.ticket = s.spent + 1
		s.due_mono_ms = due
	case .None, .Disconnected, .Unreadable, .Ambiguous:
		s.effect = .Unknown
	}
}

// The single transition. Invalid and Stale leave the state unchanged.
apply :: proc "contextless" (state: State, e: Event) -> (State, Result) {
	s := state
	if e.op == .Admit {
		if s.phase != .Empty {
			return state, .Stale
		}
		next, result := admit(e)
		return result == .Ok ? next : state, result
	}
	if s.phase == .Empty {
		return state, .Invalid
	}
	if e.op == .Reopen {
		if e.generation <= s.generation {
			return state, .Stale
		}
		s.generation = e.generation
		switch s.phase {
		case .Dispatched:
			// An unsettled dispatch has no trustworthy outcome or teardown.
			observe_live(&s, e)
			s.phase = .Closed
			s.effect = .Unknown
			s.joined = false
		case .Queued:
			switch {
			case e.cancelled:
				latch(&s, .Cancelled)
			case !e.history_continuous:
				latch(&s, .Clock_Lost)
			case !e.cancel_continuous:
				latch(&s, .Cancel_Source_Lost)
			case:
				observe_live(&s, e)
			}
		case .Closed, .Empty:
		}
		return s, .Ok
	}
	if e.generation != s.generation {
		return state, .Stale
	}
	switch e.op {
	case .Check:
		if s.phase == .Closed {
			return state, .Ignored
		}
		observe_live(&s, e)
		return s, s.stop == .None ? .Ok : .Stopped
	case .Dispatch:
		if s.phase != .Queued || e.ordinal != s.ticket || e.ordinal != s.spent + 1 || s.spent >= s.limit {
			return state, .Stale
		}
		observe_live(&s, e)
		if s.stop != .None {
			return s, .Stopped
		}
		if s.last_mono_ms < s.due_mono_ms {
			return s, .Waiting
		}
		s.spent += 1
		s.ticket = 0
		s.phase = .Dispatched
		s.effect = .Pending
		s.joined = false
		s.seen = .None
		s.seen_applied = 0
		s.seen_retry = .Absent
		s.seen_retry_ms = 0
		s.seen_mono_ms = 0
		s.conflicted = false
		return s, .Ok
	case .Observe:
		if s.phase != .Dispatched || e.ordinal != s.spent || e.kind == .None {
			return state, .Stale
		}
		if e.applied > PARTS {
			s.conflicted = true
		}
		applied := min(e.applied, PARTS)
		s.applied = max(s.applied, applied)
		retry_ms := e.retry == .Value ? e.retry_after_ms : 0
		if s.seen == .None {
			s.seen = e.kind
			s.seen_applied = applied
			s.seen_retry = e.retry
			s.seen_retry_ms = retry_ms
			s.seen_mono_ms = e.at.mono_ms
		} else if s.seen != e.kind || s.seen_applied != applied || s.seen_retry != e.retry ||
		   s.seen_retry_ms != retry_ms {
			s.conflicted = true
		} else if e.applied <= PARTS {
			return state, .Ignored
		}
		observe_live(&s, e)
		return s, .Ok
	case .Join:
		if s.phase != .Dispatched || e.ordinal != s.spent {
			return state, .Stale
		}
		observe_live(&s, e)
		if !e.cleanup_ok {
			// Missing teardown evidence keeps the slot fenced.
			s.phase = .Closed
			s.effect = .Unknown
			s.joined = false
			return s, .Ok
		}
		settle(&s)
		return s, .Ok
	case .Admit, .Reopen:
	}
	return state, .Invalid
}
