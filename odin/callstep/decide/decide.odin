package decide

// Pure decisions of one catalog step call
// (docs/migration/noko-catalog-single-step.md). No CLI, database, driver or
// transport is imported. Every value is supplied by the caller.

Route :: enum u8 {Literal, Pass, Fail, Agent}

Digest :: [32]u8

// The immutable identity bound to one reserved run ID. Strings are borrowed.
Binding :: struct {
	authority:          [16]u8,
	workflow:           string,
	sequence:           i64,
	revision, instance: Digest,
	step:               string,
	ordinal:            u32,
	node:               string,
	route:              Route,
	input:              Digest,
}

// Observed facts of one issue attempt. The zero value never issues.
Facts :: struct {
	run_right, admitted, live, source_match, route_approved: bool,
	selected_unique:                                         bool,
	selected, candidate:                                     u32,
	max_steps, host_max, plan_max:                           u32,
	elapsed_ms, timeout_ms:                                  u64,
	cancelled:                                               bool,
}

Verdict :: enum u8 {
	Issue,
	Denied,
	Not_Admitted,
	Stale,
	Route,
	Entry,
	Unreserved,
	Spent,
	No_Budget,
	Cancelled,
	Expired,
}

Phase :: enum u8 {Absent, Reserved, Issued, Joined, Terminal}

Status :: enum u8 {None, Completed, Failed, Cancelled, Timed_Out}

State :: struct {
	phase:   Phase,
	binding: Binding,
	ticket:  u64,
	issues:  u32,
	joins:   u32,
	status:  Status,
}

same_binding :: proc "contextless" (a, b: Binding) -> bool {
	return a.authority == b.authority && a.workflow == b.workflow && a.sequence == b.sequence &&
		a.revision == b.revision && a.instance == b.instance && a.step == b.step &&
		a.ordinal == b.ordinal && a.node == b.node && a.route == b.route && a.input == b.input
}

// The number of issues this call may make. One step never needs more than one.
slots :: proc "contextless" (f: Facts) -> u32 {
	return min(1, f.max_steps, f.host_max, f.plan_max)
}

// The single admission decision. reserved means this state holds the fresh
// reservation for exactly this binding.
issue_verdict :: proc "contextless" (f: Facts, reserved: bool, used: u32) -> Verdict {
	if !f.run_right {return .Denied}
	if !f.admitted {return .Not_Admitted}
	if !f.live || !f.source_match {return .Stale}
	if !f.route_approved {return .Route}
	if !f.selected_unique || f.selected != f.candidate {return .Entry}
	if !reserved {return .Unreserved}
	if used >= 1 {return .Spent}
	if slots(f) == 0 {return .No_Budget}
	if f.cancelled {return .Cancelled}
	if f.elapsed_ms >= f.timeout_ms {return .Expired}
	return .Issue
}

// Reserve a fresh state. Any existing reservation is closed to reuse.
reserve :: proc "contextless" (s: State, b: Binding, ticket: u64) -> (State, bool) {
	if s.phase != .Absent || ticket == 0 {return s, false}
	return {phase = .Reserved, binding = b, ticket = ticket}, true
}

issue :: proc "contextless" (s: State, b: Binding, f: Facts) -> (State, Verdict) {
	reserved := s.phase != .Absent && same_binding(s.binding, b)
	v := issue_verdict(f, reserved, s.issues)
	if v != .Issue {return s, v}
	if s.phase != .Reserved {return s, .Spent}
	out := s
	out.phase, out.issues = .Issued, s.issues + 1
	return out, .Issue
}

// The physical join of the issued ticket. Settlement requires it.
join :: proc "contextless" (s: State, ticket: u64) -> (State, bool) {
	if s.phase != .Issued || ticket != s.ticket {return s, false}
	out := s
	out.phase, out.joins = .Joined, s.joins + 1
	return out, true
}

// Cancellation and expiry replace a late success.
terminal_status :: proc "contextless" (executed: Status, cancelled, expired: bool) -> Status {
	if cancelled || executed == .Cancelled {return .Cancelled}
	if expired || executed == .Timed_Out {return .Timed_Out}
	if executed == .Completed {return .Completed}
	return .Failed
}

// Only the matching live ticket of the same binding settles, once. A state that
// never issued settles only as cancelled or expired.
settle :: proc "contextless" (s: State, b: Binding, ticket: u64, executed: Status, cancelled, expired: bool) -> (State, bool) {
	if ticket != s.ticket || !same_binding(s.binding, b) {return s, false}
	if s.phase != .Joined && !(s.phase == .Reserved && (cancelled || expired)) {return s, false}
	out := s
	out.phase = .Terminal
	out.status = terminal_status(executed, cancelled, expired)
	return out, true
}
