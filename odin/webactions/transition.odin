package webactions

// Typed transitions of one target. The host serializes calls, performs the
// returned effect and only then commits the successor.

Phase :: enum u8 {
	Absent, // not admitted by this process
	Stopped,
	Open,
	Running,
	Cancelling,
	Frozen, // uncertain commit, until restart
}

Kind :: enum u8 {
	Create,
	Start,
	Stop,
	Run,
	Cancel,
	Cancel_Session,
	Reload,
}

Outcome :: enum u8 {
	Created,
	Admitted,
	Applied,
	Unchanged,
	Accepted,
	Forbidden,
	Unknown,
	Unknown_Execution,
	Stale,
	Closed,
	Busy,
	Not_Running,
	Exhausted,
	Frozen,
	Unavailable,
}

Effect :: enum u8 {
	None,
	Admit,
	Launch,
	Signal,
	Swap,
}

Command :: struct {
	kind:       Kind,
	generation: u64, // the expected version
	// Run: the new session id chosen by the host. Cancel_Session: the named one.
	session:    u64,
	plan:       u64, // Create and Reload: tag of the candidate plan
	existing:   bool, // Create: the durable row was already there
}

Receipt :: struct {
	outcome:    Outcome,
	generation: u64,
	phase:      Phase,
	session:    u64, // zero when not applicable
}

@(private)
Latest :: struct {
	present:    bool,
	kind:       Kind,
	generation: u64,
	session:    u64,
	receipt:    Receipt,
}

Target :: struct {
	phase:      Phase,
	generation: u64,
	session:    u64, // the current or latest launched session
	plan:       u64,
	latest:     Latest,
}

Decision :: struct {
	next:    Target,
	receipt: Receipt,
	effect:  Effect,
	replay:  bool, // an exact repeat of the latest accepted request
}

// Proven in proofs/Bound.lean: exactly generation + change <= max(u64).
version_fits :: proc "contextless" (generation, change: u64) -> bool {
	return change <= max(u64) - generation
}

active :: proc "contextless" (phase: Phase) -> bool {
	return phase == .Running || phase == .Cancelling
}

@(private)
answer :: proc "contextless" (t: Target, outcome: Outcome) -> Decision {
	receipt := Receipt{outcome, t.generation, t.phase, t.session if active(t.phase) else 0}
	return {next = t, receipt = receipt}
}

@(private)
accept :: proc "contextless" (next: Target, c: Command, outcome: Outcome, effect: Effect, session: u64) -> Decision {
	n := next
	receipt := Receipt{outcome, n.generation, n.phase, session}
	named := c.session if c.kind == .Cancel_Session else 0
	n.latest = {true, c.kind, c.generation, named, receipt}
	return {next = n, receipt = receipt, effect = effect}
}

// The only decision of an operation. authority is the live write opt-in.
decide :: proc "contextless" (t: Target, c: Command, authority: bool) -> Decision {
	if !authority {return {next = t, receipt = {outcome = .Forbidden}}}
	if c.kind == .Create {
		if t.phase == .Frozen {return answer(t, .Frozen)}
		if t.phase != .Absent {return answer(t, .Unchanged)}
		next := Target{phase = .Stopped, generation = 1, plan = c.plan}
		outcome := Outcome.Admitted if c.existing else .Created
		return {next = next, receipt = {outcome, 1, .Stopped, 0}, effect = .Admit}
	}
	if t.phase == .Absent {return {next = t, receipt = {outcome = .Unknown}}}
	named := c.session if c.kind == .Cancel_Session else 0
	if t.latest.present && t.latest.kind == c.kind && t.latest.generation == c.generation && t.latest.session == named {
		return {next = t, receipt = t.latest.receipt, replay = true}
	}
	if t.phase == .Frozen {return answer(t, .Frozen)}
	if c.generation != t.generation {return answer(t, .Stale)}
	n := t
	switch c.kind {
	case .Create: // handled above
	case .Start:
		if t.phase != .Stopped {return answer(t, .Unchanged)}
		if !version_fits(t.generation, 1) {return answer(t, .Exhausted)}
		n.generation += 1
		n.phase = .Open
		return accept(n, c, .Applied, .None, 0)
	case .Stop:
		if active(t.phase) {return answer(t, .Busy)}
		if t.phase != .Open {return answer(t, .Unchanged)}
		if !version_fits(t.generation, 1) {return answer(t, .Exhausted)}
		n.generation += 1
		n.phase = .Stopped
		return accept(n, c, .Applied, .None, 0)
	case .Run:
		if active(t.phase) {return answer(t, .Busy)}
		if t.phase != .Open {return answer(t, .Closed)}
		if c.session == 0 {return answer(t, .Unavailable)}
		if !version_fits(t.generation, 1) {return answer(t, .Exhausted)}
		n.generation += 1
		n.phase = .Running
		n.session = c.session
		return accept(n, c, .Accepted, .Launch, c.session)
	case .Cancel, .Cancel_Session:
		foreign_session := c.kind == .Cancel_Session && c.session != t.session
		if foreign_session {return answer(t, .Unknown_Execution)}
		if !active(t.phase) {return answer(t, .Not_Running)}
		if t.phase == .Cancelling {return answer(t, .Unchanged)}
		n.phase = .Cancelling
		return accept(n, c, .Accepted, .Signal, n.session)
	case .Reload:
		if active(t.phase) {return answer(t, .Busy)}
		if c.plan == t.plan {return answer(t, .Unchanged)}
		if !version_fits(t.generation, 1) {return answer(t, .Exhausted)}
		n.generation += 1
		n.plan = c.plan
		return accept(n, c, .Applied, .Swap, 0)
	}
	return answer(t, .Unavailable)
}

// Commit after the effect. A failed effect keeps the prior target unchanged.
commit :: proc "contextless" (t: Target, d: Decision, effected: bool) -> (Target, Receipt) {
	if !effected && d.effect != .None {
		return t, answer(t, .Unavailable).receipt
	}
	return d.next, d.receipt
}

// Completion of a session. A completion that does not match the reservation is
// ignored. An uncertain commit freezes the target.
settle :: proc "contextless" (t: Target, session: u64, uncertain: bool) -> (Target, bool) {
	if !active(t.phase) || session != t.session {return t, false}
	n := t
	n.phase = .Frozen if uncertain else .Open
	return n, true
}
