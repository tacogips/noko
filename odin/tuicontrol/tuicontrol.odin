// Package tuicontrol decides what `noko tui --control` may do. It is a pure
// value transition: it owns no handle, reads no clock and performs no effect.
// The caller feeds decoded events with a monotonic millisecond clock and runs
// the returned Effect. It also decides what the run list of `noko tui` reads
// next (runs.odin).
//
// Contract: docs/migration/noko-terminal-control.md
package tuicontrol

ATTEMPTS :: u64(3)
ATTEMPT_BUDGET_MS :: u64(1000)
CONTROL_BUDGET_MS :: u64(3000)
POLL_MS :: u64(2000)
// The three waits plus the three request budgets of one recovery cycle.
CYCLE_BOUND_MS :: u64(3700)

// A pinned target. pin commits the profile, settings revision, store identity
// and run binding. The caller computes it and this package only compares it.
Target :: struct {
	pin:    [32]u8,
	run_id: u64,
}

Head :: struct {
	revision: u64,
	chain:    [32]u8,
	terminal: bool,
}

Proposal :: struct {
	target:     Target,
	head:       Head,
	generation: u64,
}

Link :: enum u8 {Recovering, Live, Offline}

// Armed waits for the prompt to be drawn. Only Ready accepts a confirmation.
Phase :: enum u8 {Idle, Armed, Ready, Sending, Verifying}

Pending :: enum u8 {None, Read, Cancel}

Notice :: enum u8 {None, Stale, Mismatch, Disarmed, Not_Eligible, Confirmed, Refused, Busy, Unknown, Exhausted}

State :: struct {
	link:        Link,
	phase:       Phase,
	pending:     Pending,
	notice:      Notice,
	has_view:    bool,
	fresh:       bool, // the view may be proposed
	latched:     bool, // latch holds a proposal whose outcome is unknown
	closed:      bool,
	view_target: Target,
	view_head:   Head,
	proposal:    Proposal,
	latch:       Proposal,
	expected:    u64, // revision a confirmed cancel must be reread at
	generation:  u64,
	request:     u64,
	deadline:    u64,
	retry_at:    u64,
	poll_at:     u64,
	attempts:    u64, // of the current recovery cycle
	spent:       u64, // waits and budgets scheduled in the current cycle
}

Event_Kind :: enum u8 {Tick, Arm, Confirm, Back, Refresh, Disturb, Quit, Drawn, Hidden, Reply, Lost}

Status :: enum u8 {Ok, Busy, Refused, Failed}

// generation and request echo a Reply or Lost. status, target and head are
// read for a Reply only. For a successful Cancel reply head.revision is the
// revision the owner confirmed.
Event :: struct {
	kind:       Event_Kind,
	now:        u64,
	generation: u64,
	request:    u64,
	status:     Status,
	target:     Target,
	head:       Head,
}

// Start retires any worker, spawns a fresh one and sends a read to it.
Effect_Kind :: enum u8 {None, Start, Read, Cancel, Retire}

Effect :: struct {
	kind:       Effect_Kind,
	generation: u64,
	request:    u64,
	target:     Target,
	revision:   u64,
	chain:      [32]u8,
}

// Callers keep spent <= limit. The subtraction cannot wrap.
fits_budget :: proc(spent, cost, limit: u64) -> bool {
	return cost <= limit - spent
}

// Wait before the recovery attempt with this zero based index.
delay_ms :: proc(index: u64) -> u64 {
	switch index {
	case 0:
		return 100
	case 1:
		return 200
	}
	return 400
}

// The first cycle begins exactly like any later outage.
start :: proc(s: ^State, now: u64) {
	s^ = {}
	if !schedule(s, now) {_ = wedge(s)}
}

step :: proc(s: ^State, e: Event) -> Effect {
	if s.closed {return {}}
	switch e.kind {
	case .Tick:
		return tick(s, e.now)
	case .Arm:
		arm(s)
	case .Confirm:
		return confirm(s, e.now)
	case .Back, .Disturb:
		disarm(s)
	case .Refresh:
		return refresh(s, e.now)
	case .Quit:
		// Quit never requests and never rolls back an admitted request.
		disarm(s)
		s.closed = true
	case .Drawn:
		if s.phase == .Armed && s.pending == .None && s.link == .Live {s.phase = .Ready}
	case .Hidden:
		disarm(s)
	case .Reply:
		return reply(s, e)
	case .Lost:
		return lost(s, e)
	}
	return {}
}

@(private)
disarm :: proc(s: ^State) {
	if s.phase == .Armed || s.phase == .Ready {s.phase = .Idle}
}

// A counter or clock at its end stops the session for good. Nothing wraps.
@(private)
wedge :: proc(s: ^State) -> Effect {
	s.link, s.phase, s.pending, s.fresh = .Offline, .Idle, .None, false
	s.notice = .Exhausted
	s.closed = true
	return {kind = .Retire}
}

@(private)
after :: proc(now, ms: u64) -> (u64, bool) {
	if ms > max(u64) - now {return 0, false}
	return now + ms, true
}

// Plan the next attempt of this cycle, or go offline when none is left.
@(private)
schedule :: proc(s: ^State, now: u64) -> bool {
	if s.attempts >= ATTEMPTS {
		s.link = .Offline
		return true
	}
	wait := delay_ms(s.attempts)
	cost := wait + ATTEMPT_BUDGET_MS
	if !fits_budget(s.spent, cost, CYCLE_BOUND_MS) {
		s.link = .Offline
		return true
	}
	at, ok := after(now, wait)
	if !ok {return false}
	s.spent += cost
	s.retry_at = at
	s.link = .Recovering
	return true
}

// The view is stale from this moment. The worker is retired.
@(private)
fail :: proc(s: ^State, now: u64, notice: Notice) -> Effect {
	s.pending, s.fresh, s.phase = .None, false, .Idle
	s.notice = notice
	if !schedule(s, now) {return wedge(s)}
	return {kind = .Retire}
}

// The proposal may have committed. It is never submitted again.
@(private)
latch :: proc(s: ^State) {
	s.latched = true
	s.latch = s.proposal
}

@(private)
awaiting_outcome :: proc(s: ^State) -> bool {
	return s.pending == .Cancel || s.phase == .Verifying
}

@(private)
abandon :: proc(s: ^State, now: u64) -> Effect {
	if awaiting_outcome(s) {
		latch(s)
		return fail(s, now, .Unknown)
	}
	return fail(s, now, .Stale)
}

@(private)
issue :: proc(s: ^State, now: u64, kind: Effect_Kind, budget: u64) -> Effect {
	if s.request == max(u64) {return wedge(s)}
	deadline, ok := after(now, budget)
	if !ok {return wedge(s)}
	s.request += 1
	s.deadline = deadline
	s.pending = .Cancel if kind == .Cancel else .Read
	return {kind = kind, generation = s.generation, request = s.request}
}

@(private)
tick :: proc(s: ^State, now: u64) -> Effect {
	if s.pending != .None {
		if now >= s.deadline {return abandon(s, now)}
		return {}
	}
	switch s.link {
	case .Recovering:
		if now < s.retry_at {return {}}
		if s.generation == max(u64) {return wedge(s)}
		s.generation += 1
		s.attempts += 1
		return issue(s, now, .Start, ATTEMPT_BUDGET_MS)
	case .Live:
		// An open prompt is not polled. The owner fences its revision anyway.
		if s.phase == .Idle && now >= s.poll_at {return issue(s, now, .Read, ATTEMPT_BUDGET_MS)}
	case .Offline:
	}
	return {}
}

@(private)
eligible :: proc(s: ^State) -> bool {
	if s.link != .Live || !s.fresh || !s.has_view || s.pending == .Cancel || s.view_head.terminal {return false}
	return !(s.latched && s.latch.target == s.view_target && s.latch.head.revision == s.view_head.revision)
}

@(private)
arm :: proc(s: ^State) {
	if s.phase == .Armed || s.phase == .Ready {
		disarm(s)
		return
	}
	if s.phase != .Idle {return}
	if !eligible(s) {
		s.notice = .Not_Eligible
		return
	}
	s.proposal = {target = s.view_target, head = s.view_head, generation = s.generation}
	s.phase = .Armed
	s.notice = .None
}

@(private)
confirm :: proc(s: ^State, now: u64) -> Effect {
	if s.phase == .Armed {
		// The prompt was not on screen when this key was read.
		s.phase = .Idle
		s.notice = .Disarmed
		return {}
	}
	if s.phase != .Ready {return {}}
	current := Proposal{target = s.view_target, head = s.view_head, generation = s.generation}
	if s.pending != .None || !eligible(s) || s.proposal != current {
		disarm(s)
		s.notice = .Disarmed
		return {}
	}
	s.phase = .Sending
	s.notice = .None
	effect := issue(s, now, .Cancel, CONTROL_BUDGET_MS)
	if effect.kind == .Cancel {
		effect.target = s.proposal.target
		effect.revision = s.proposal.head.revision
		effect.chain = s.proposal.head.chain
	}
	return effect
}

@(private)
refresh :: proc(s: ^State, now: u64) -> Effect {
	disarm(s)
	switch s.link {
	case .Offline:
		s.attempts, s.spent = 0, 0
		if !schedule(s, now) {return wedge(s)}
	case .Live:
		// A read in flight already answers this request.
		if s.pending == .None && s.phase == .Idle {return issue(s, now, .Read, ATTEMPT_BUDGET_MS)}
	case .Recovering:
	}
	return {}
}

// A newer view of the same pinned target. Equal revisions must be identical.
@(private)
continues :: proc(s: ^State, target: Target, head: Head) -> bool {
	if !s.has_view {return true}
	if target != s.view_target || head.revision < s.view_head.revision {return false}
	return head.revision > s.view_head.revision || head == s.view_head
}

@(private)
reply :: proc(s: ^State, e: Event) -> Effect {
	if s.pending == .None || e.generation != s.generation || e.request != s.request {return {}}
	// A late reply is left to the deadline.
	if e.now >= s.deadline {return {}}
	if s.pending == .Cancel {return cancel_reply(s, e)}
	if e.status != .Ok {return abandon(s, e.now)}
	if !continues(s, e.target, e.head) {
		if s.phase == .Verifying {latch(s)}
		return fail(s, e.now, .Mismatch)
	}
	if s.phase == .Armed || s.phase == .Ready {
		if e.target != s.proposal.target || e.head != s.proposal.head {
			s.phase = .Idle
			s.notice = .Disarmed
		}
	}
	if s.phase == .Verifying {
		if e.head.revision == s.expected && e.head.terminal {
			s.notice = .Confirmed
		} else {
			latch(s)
			s.notice = .Unknown
		}
		s.phase = .Idle
	} else if s.notice == .Stale || s.notice == .Mismatch {
		s.notice = .None
	}
	s.view_target, s.view_head = e.target, e.head
	s.has_view, s.fresh, s.link = true, true, .Live
	s.pending = .None
	s.attempts, s.spent = 0, 0
	at, ok := after(e.now, POLL_MS)
	if !ok {return wedge(s)}
	s.poll_at = at
	return {}
}

@(private)
cancel_reply :: proc(s: ^State, e: Event) -> Effect {
	switch e.status {
	case .Ok:
		if e.target != s.proposal.target || e.head.revision <= s.proposal.head.revision {return abandon(s, e.now)}
		// Confirmed only after a matching durable reread.
		s.phase = .Verifying
		s.expected = e.head.revision
		return issue(s, e.now, .Read, ATTEMPT_BUDGET_MS)
	case .Refused, .Busy:
		// Nothing changed. A fresh read and a new confirmation are required.
		s.pending, s.phase, s.fresh = .None, .Idle, false
		s.notice = .Refused if e.status == .Refused else .Busy
		s.poll_at = e.now
	case .Failed:
		return abandon(s, e.now)
	}
	return {}
}

@(private)
lost :: proc(s: ^State, e: Event) -> Effect {
	if e.generation != s.generation {return {}}
	// A retired worker has nothing left to lose.
	if s.pending == .None && s.link != .Live {return {}}
	return abandon(s, e.now)
}
