package webeditor

// Process-owned jobs and their observed executions. One writer. Storage is
// reserved up front, nothing is evicted and terminal records are frozen.

SESSIONS :: 64
EXECUTIONS :: 128

Token :: [TOKEN_LEN]u8

State :: enum u8 {
	Accepted,
	Running,
	Succeeded,
	Failed,
	Cancelled,
}

Outcome :: enum u8 {
	Pending,
	Succeeded,
	Failed,
	Cancelled,
}

state_text :: proc(s: State) -> string {
	switch s {
	case .Accepted: return "accepted"
	case .Running: return "running"
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	}
	return ""
}

outcome_text :: proc(o: Outcome) -> string {
	switch o {
	case .Pending: return "pending"
	case .Succeeded: return "succeeded"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	}
	return ""
}

terminal :: proc(s: State) -> bool {
	return s == .Succeeded || s == .Failed || s == .Cancelled
}

Execution :: struct {
	id:         Token,
	step, node: Small,
	outcome:    Outcome,
}

Session :: struct {
	launch, session:  Token,
	source, workflow: Small,
	revision:         Revision,
	state:            State,
	live:             bool, // the last execution awaits settlement
	count:            int,
	executions:       [EXECUTIONS]Execution,
}

Registry :: struct {
	generation: u64, // fresh for each serving process
	capacity:   int, // at most SESSIONS
	revoked:    bool,
	count:      int,
	sessions:   [SESSIONS]Session,
}

Ticket :: struct {
	generation: u64,
	slot:       int,
	serial:     int, // execution count after issue
}

registry_init :: proc(r: ^Registry, generation: u64, capacity: int) {
	r^ = {}
	r.generation = generation
	r.capacity = clamp(capacity, 0, SESSIONS)
}

@(private)
token_used :: proc(r: ^Registry, t: Token) -> bool {
	for i in 0 ..< r.count {
		s := &r.sessions[i]
		if s.launch == t || s.session == t {return true}
		for k in 0 ..< s.count {
			if s.executions[k].id == t {return true}
		}
	}
	return false
}

// Register one accepted job, or nothing.
reserve :: proc(r: ^Registry, launch, session: Token, source, workflow: string, revision: Revision) -> (slot: int, status: Status) {
	if r.revoked || !fits(u64(r.count), 1, u64(r.capacity)) {return -1, .Unavailable}
	if launch == session || token_used(r, launch) || token_used(r, session) {return -1, .Conflict}
	slot = r.count
	s := &r.sessions[slot]
	s.launch, s.session, s.revision = launch, session, revision
	s.source, s.workflow = small(source), small(workflow)
	s.state = .Accepted
	r.count += 1
	return slot, .Accepted
}

// Preflight a token before issuing work to the scheduler.
execution_token_available :: proc(r: ^Registry, id: Token) -> bool {
	return !r.revoked && !token_used(r, id)
}

// Record the start of one actual execution.
issue :: proc(r: ^Registry, slot: int, id: Token, step, node: string) -> (ticket: Ticket, ok: bool) {
	if r.revoked || slot < 0 || slot >= r.count {return}
	s := &r.sessions[slot]
	if terminal(s.state) || s.live || !fits(u64(s.count), 1, EXECUTIONS) || token_used(r, id) {return}
	e := &s.executions[s.count]
	e.id = id
	e.step = small(step)
	e.node = small(node)
	e.outcome = .Pending
	s.count += 1
	s.state = .Running
	s.live = true
	return {r.generation, slot, s.count}, true
}

// Accept exactly the live ticket of this owner. last marks a successful sink.
settle :: proc(r: ^Registry, t: Ticket, succeeded, last: bool) -> bool {
	if t.generation != r.generation || t.slot < 0 || t.slot >= r.count {return false}
	s := &r.sessions[t.slot]
	if s.state != .Running || !s.live || t.serial != s.count {return false}
	s.executions[s.count - 1].outcome = .Succeeded if succeeded else .Failed
	s.live = false
	if !succeeded {
		s.state = .Failed
	} else if last {
		s.state = .Succeeded
	}
	return true
}

@(private)
stop :: proc(s: ^Session) {
	if s.live {s.executions[s.count - 1].outcome = .Cancelled}
	s.live = false
	s.state = .Cancelled
}

// Cancel only the named nonterminal job of this owner.
cancel :: proc(r: ^Registry, generation: u64, session: Token) -> bool {
	if generation != r.generation {return false}
	for i in 0 ..< r.count {
		s := &r.sessions[i]
		if s.session != session {continue}
		if terminal(s.state) {return false}
		stop(s)
		return true
	}
	return false
}

// Shutdown: revoke and cancel only this registry's jobs.
drain :: proc(r: ^Registry) {
	r.revoked = true
	for i in 0 ..< r.count {
		if !terminal(r.sessions[i].state) {stop(&r.sessions[i])}
	}
}

find_launch :: proc(r: ^Registry, id: string) -> (^Session, bool) {
	for i in 0 ..< r.count {
		if string(r.sessions[i].launch[:]) == id {return &r.sessions[i], true}
	}
	return nil, false
}

find_session :: proc(r: ^Registry, id: string) -> (^Session, bool) {
	for i in 0 ..< r.count {
		if string(r.sessions[i].session[:]) == id {return &r.sessions[i], true}
	}
	return nil, false
}

find_execution :: proc(s: ^Session, id: string) -> (int, bool) {
	for i in 0 ..< s.count {
		if string(s.executions[i].id[:]) == id {return i, true}
	}
	return 0, false
}
