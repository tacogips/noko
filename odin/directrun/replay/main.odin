package main

// ITF replay of odin/directrun/model.qnt through the public production
// decisions. Each step uses the recorded inputs only. Expected fields are
// decoded on their own, compared and never written into the state.
//
// A mutant build adds -define:DIRECTRUN_MUTANT=NAME. The mutants are
// ignore_unsupported_flag, skip_caller_check, allow_cross_authority,
// allow_self_call, missing_grant, second_issue, deadline_equality and
// late_success.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import dr ".."

MUTANT :: #config(DIRECTRUN_MUTANT, "")

TOP_VARS := [?]string{"op", "argv", "mode", "req", "ticketArg", "executed", "lateCancel", "expired", "st"}
ARGV_FIELDS := [?]string{"conflict", "unsupported", "missing", "partialGrant", "outOfRange", "badSnapshot"}
REQ_FIELDS := [?]string {
	"runRight", "callerLive", "callerMatch", "targetLive", "targetMatch", "sameAuthority", "distinct_ids",
	"admitted", "routeOk", "caller", "target", "maxSteps", "elapsed", "timeout", "cancelled",
}
ST_FIELDS := [?]string {
	"admission", "mode", "phase", "bCaller", "bTarget", "ticket", "issues", "joins", "status", "verdict",
}

Op :: enum u8 {Init, Admit, Reserve, Issue, Join, Settle, Readback}

Action :: struct {
	op:                   Op,
	argv:                 dr.Argv_Facts,
	chosen:               string,
	facts:                dr.Call_Facts,
	identity:             dr.Digest,
	ticket:               int,
	executed:             dr.Status,
	late_cancel, expired: bool,
}

State :: struct {
	core:                     dr.State,
	admission, mode, verdict: string,
}

Expected :: struct {
	admission, mode, phase, status, verdict:    string,
	b_caller, b_target, ticket, issues, joins: int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(row: q.Record, name: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < 0 || x > 200 {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

flag :: proc(row: q.Record, name: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(row, name))
}

status_name :: proc(s: dr.Status) -> string {
	switch s {
	case .None: return "none"
	case .Completed: return "completed"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	case .Timed_Out: return "timed_out"
	}
	return "?"
}

phase_name :: proc(p: dr.Phase) -> string {
	switch p {
	case .Absent: return "absent"
	case .Reserved: return "reserved"
	case .Issued: return "issued"
	case .Joined: return "joined"
	case .Terminal: return "terminal"
	}
	return "?"
}

verdict_name :: proc(v: dr.Verdict) -> string {
	switch v {
	case .Issue: return "Issue"
	case .Denied: return "Denied"
	case .Caller_Dead: return "Caller_Dead"
	case .Caller_Stale: return "Caller_Stale"
	case .Target_Dead: return "Target_Dead"
	case .Target_Stale: return "Target_Stale"
	case .Authority: return "Authority"
	case .Self_Call: return "Self_Call"
	case .Not_Admitted: return "Not_Admitted"
	case .Route: return "Route"
	case .Unreserved: return "Unreserved"
	case .Spent: return "Spent"
	case .No_Budget: return "No_Budget"
	case .Cancelled: return "Cancelled"
	case .Expired: return "Expired"
	}
	return "?"
}

admission_name :: proc(a: dr.Admission) -> string {
	switch a {
	case .Admit: return "Admit"
	case .Conflict: return "Conflict"
	case .Unsupported: return "Unsupported"
	case .Missing: return "Missing"
	case .Partial_Grant: return "Partial_Grant"
	case .Out_Of_Range: return "Out_Of_Range"
	case .Bad_Snapshot: return "Bad_Snapshot"
	}
	return "?"
}

decode_argv :: proc(row: q.Record) -> (a: dr.Argv_Facts, err: q.Decode_Error) {
	q.require_exact_fields(row, ARGV_FIELDS[:]) or_return
	a.conflict = flag(row, "conflict") or_return
	a.unsupported = flag(row, "unsupported") or_return
	a.missing = flag(row, "missing") or_return
	a.partial_grant = flag(row, "partialGrant") or_return
	a.out_of_range = flag(row, "outOfRange") or_return
	a.bad_snapshot = flag(row, "badSnapshot") or_return
	return
}

decode_request :: proc(row: q.Record, out: ^Action) -> (err: q.Decode_Error) {
	q.require_exact_fields(row, REQ_FIELDS[:]) or_return
	f := &out.facts
	f.run_right = flag(row, "runRight") or_return
	f.caller_live = flag(row, "callerLive") or_return
	f.caller_match = flag(row, "callerMatch") or_return
	f.target_live = flag(row, "targetLive") or_return
	f.target_match = flag(row, "targetMatch") or_return
	f.same_authority = flag(row, "sameAuthority") or_return
	f.distinct_workflows = flag(row, "distinct_ids") or_return
	f.target_admitted = flag(row, "admitted") or_return
	f.route_approved = flag(row, "routeOk") or_return
	f.cancelled = flag(row, "cancelled") or_return
	f.host_max, f.plan_max = dr.MAX_STEP_BUDGET, dr.MAX_STEP_BUDGET
	out.identity[0] = u8(ranged(row, "caller") or_return)
	out.identity[1] = u8(ranged(row, "target") or_return)
	f.max_steps = u32(ranged(row, "maxSteps") or_return)
	f.elapsed_ms = u64(ranged(row, "elapsed") or_return)
	f.timeout_ms = u64(ranged(row, "timeout") or_return)
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, TOP_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	switch name {
	case "init": out.op = .Init
	case "admit": out.op = .Admit
	case "reserve": out.op = .Reserve
	case "issue": out.op = .Issue
	case "join": out.op = .Join
	case "settle": out.op = .Settle
	case "readback": out.op = .Readback
	case: return out, fault("unknown op")
	}
	argv := q.expect_record(q.field_value(row, "argv")) or_return
	out.argv = decode_argv(argv) or_return
	mode := q.expect_string(q.field_value(row, "mode")) or_return
	switch mode {
	case "none": out.chosen = "none"
	case "standalone": out.chosen = "standalone"
	case "catalog": out.chosen = "catalog"
	case "call": out.chosen = "call"
	case: return out, fault("unknown mode")
	}
	request := q.expect_record(q.field_value(row, "req")) or_return
	decode_request(request, &out) or_return
	out.ticket = ranged(row, "ticketArg") or_return
	executed := q.expect_string(q.field_value(row, "executed")) or_return
	known := false
	for s in dr.Status {
		if status_name(s) == executed {out.executed, known = s, true}
	}
	if !known {return out, fault("unknown result")}
	out.late_cancel = flag(row, "lateCancel") or_return
	out.expired = flag(row, "expired") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, TOP_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.admission = q.expect_string(q.field_value(st, "admission")) or_return
	e.mode = q.expect_string(q.field_value(st, "mode")) or_return
	e.phase = q.expect_string(q.field_value(st, "phase")) or_return
	e.status = q.expect_string(q.field_value(st, "status")) or_return
	e.verdict = q.expect_string(q.field_value(st, "verdict")) or_return
	e.b_caller = ranged(st, "bCaller") or_return
	e.b_target = ranged(st, "bTarget") or_return
	e.ticket = ranged(st, "ticket") or_return
	e.issues = ranged(st, "issues") or_return
	e.joins = ranged(st, "joins") or_return
	return
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {return false}
	s^ = {admission = "none", mode = "none", verdict = "none"}
	return true
}

facts_of :: proc(a: Action) -> dr.Call_Facts {
	f := a.facts
	when MUTANT == "skip_caller_check" {f.caller_live, f.caller_match = true, true}
	when MUTANT == "allow_cross_authority" {f.same_authority = true}
	when MUTANT == "allow_self_call" {f.distinct_workflows = true}
	when MUTANT == "missing_grant" {f.route_approved = true}
	when MUTANT == "deadline_equality" {
		if f.elapsed_ms == f.timeout_ms && f.elapsed_ms > 0 {f.elapsed_ms -= 1}
	}
	return f
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Admit:
		argv := a.argv
		when MUTANT == "ignore_unsupported_flag" {argv.unsupported = false}
		result := dr.decide_admission(argv)
		s.admission = admission_name(result)
		s.verdict = s.admission
		s.mode = a.chosen if result == .Admit else "none"
	case .Reserve:
		next, ok := dr.reserve(s.core, a.identity, u64(a.ticket))
		s.core = next
		s.verdict = "Reserved" if ok else "Refused"
	case .Issue:
		current := s.core
		when MUTANT == "second_issue" {
			if current.phase == .Issued {current.phase, current.issues = .Reserved, 0}
		}
		next, verdict := dr.issue(current, a.identity, facts_of(a))
		if verdict == .Issue {
			when MUTANT == "second_issue" {next.issues = s.core.issues + 1}
			s.core = next
		}
		s.verdict = verdict_name(verdict)
	case .Join:
		next, ok := dr.join(s.core, u64(a.ticket))
		s.core = next
		s.verdict = "Joined" if ok else "Refused"
	case .Settle:
		cancelled := a.late_cancel
		when MUTANT == "late_success" {cancelled = false}
		next, ok := dr.settle(s.core, a.identity, u64(a.ticket), a.executed, cancelled, a.expired)
		s.core = next
		s.verdict = "Settled" if ok else "Refused"
	case .Readback:
		s.verdict = "Read"
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	c := s.core
	ok := q.check_field(diffs, "admission", e.admission, s.admission)
	ok = q.check_field(diffs, "mode", e.mode, s.mode) && ok
	ok = q.check_field(diffs, "phase", e.phase, phase_name(c.phase)) && ok
	ok = q.check_field(diffs, "status", e.status, status_name(c.status)) && ok
	ok = q.check_field(diffs, "verdict", e.verdict, s.verdict) && ok
	ok = q.check_field(diffs, "bCaller", e.b_caller, int(c.identity[0])) && ok
	ok = q.check_field(diffs, "bTarget", e.b_target, int(c.identity[1])) && ok
	ok = q.check_field(diffs, "ticket", e.ticket, int(c.ticket)) && ok
	ok = q.check_field(diffs, "issues", e.issues, int(c.issues)) && ok
	ok = q.check_field(diffs, "joins", e.joins, int(c.joins)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init: return "init"
	case .Admit: return "admit"
	case .Reserve: return "reserve"
	case .Issue: return "issue"
	case .Join: return "join"
	case .Settle: return "settle"
	case .Readback: return "readback"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "directrun",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
