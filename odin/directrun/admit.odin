// Package directrun holds the pure decisions of `noko run` and
// `noko workflow-call` (docs/migration/noko-legacy-direct-run.md). It reads
// argv and supplied facts only. No file, store, process or transport is opened.
package directrun

Digest :: [32]u8

// Why an argv was refused. The zero value admits.
Admission :: enum u8 {
	Admit,
	Conflict,
	Unsupported,
	Missing,
	Partial_Grant,
	Out_Of_Range,
	Bad_Snapshot,
}

// Observed defects of one argv. Several can hold at once.
Argv_Facts :: struct {
	conflict, unsupported, missing, partial_grant, out_of_range, bad_snapshot: bool,
}

// The order is the refusal precedence. Conflicts precede unsupported flags.
decide_admission :: proc "contextless" (f: Argv_Facts) -> Admission {
	if f.conflict {return .Conflict}
	if f.unsupported {return .Unsupported}
	if f.missing {return .Missing}
	if f.partial_grant {return .Partial_Grant}
	if f.out_of_range {return .Out_Of_Range}
	if f.bad_snapshot {return .Bad_Snapshot}
	return .Admit
}

// Observed facts of one cross-workflow issue. The zero value never issues.
Call_Facts :: struct {
	run_right, caller_live, caller_match, target_live, target_match: bool,
	same_authority, distinct_workflows, target_admitted, route_approved: bool,
	max_steps, host_max, plan_max: u32,
	elapsed_ms, timeout_ms:        u64,
	cancelled:                     bool,
}

Verdict :: enum u8 {
	Issue,
	Denied,
	Caller_Dead,
	Caller_Stale,
	Target_Dead,
	Target_Stale,
	Authority,
	Self_Call,
	Not_Admitted,
	Route,
	Unreserved,
	Spent,
	No_Budget,
	Cancelled,
	Expired,
}

// One call runs the admitted target at most once.
slots :: proc "contextless" (f: Call_Facts) -> u32 {
	return min(1, f.max_steps, f.host_max, f.plan_max)
}

issue_verdict :: proc "contextless" (f: Call_Facts, reserved: bool, used: u32) -> Verdict {
	if !f.run_right {return .Denied}
	if !f.caller_live {return .Caller_Dead}
	if !f.caller_match {return .Caller_Stale}
	if !f.target_live {return .Target_Dead}
	if !f.target_match {return .Target_Stale}
	if !f.same_authority {return .Authority}
	if !f.distinct_workflows {return .Self_Call}
	if !f.target_admitted {return .Not_Admitted}
	if !f.route_approved {return .Route}
	if !reserved {return .Unreserved}
	if used >= 1 {return .Spent}
	if slots(f) == 0 {return .No_Budget}
	if f.cancelled {return .Cancelled}
	if f.elapsed_ms >= f.timeout_ms {return .Expired}
	return .Issue
}

Phase :: enum u8 {Absent, Reserved, Issued, Joined, Terminal}

Status :: enum u8 {None, Completed, Failed, Cancelled, Timed_Out}

State :: struct {
	phase:    Phase,
	identity: Digest,
	ticket:   u64,
	issues:   u32,
	joins:    u32,
	status:   Status,
}

reserve :: proc "contextless" (s: State, identity: Digest, ticket: u64) -> (State, bool) {
	if s.phase != .Absent || ticket == 0 {return s, false}
	return {phase = .Reserved, identity = identity, ticket = ticket}, true
}

issue :: proc "contextless" (s: State, identity: Digest, f: Call_Facts) -> (State, Verdict) {
	reserved := s.phase != .Absent && s.identity == identity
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

// Only the live ticket of the same identity settles, once. A state that never
// issued settles only as cancelled or expired.
settle :: proc "contextless" (s: State, identity: Digest, ticket: u64, executed: Status, cancelled, expired: bool) -> (State, bool) {
	if ticket != s.ticket || s.identity != identity {return s, false}
	if s.phase != .Joined && !(s.phase == .Reserved && (cancelled || expired)) {return s, false}
	out := s
	out.phase = .Terminal
	out.status = terminal_status(executed, cancelled, expired)
	return out, true
}
