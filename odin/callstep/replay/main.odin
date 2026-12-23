package main

// ITF replay of odin/callstep/callstep.qnt through the public production
// decisions. Each step uses the recorded inputs only. Expected fields are
// decoded on their own, compared and never written into the state.
//
// A mutant build adds -define:CALLSTEP_MUTANT=NAME. The mutants are
// entry_substitution, ignored_instance, missing_grant, second_issue,
// deadline_equality, late_success and route_reuse.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import cd "../decide"

MUTANT :: #config(CALLSTEP_MUTANT, "")

TOP_VARS := [?]string{"op", "req", "ticketArg", "executed", "lateCancel", "expired", "st"}
REQ_FIELDS := [?]string {
	"runRight", "admitted", "live", "sourceMatch", "routeOk", "unique", "selected", "candidate",
	"seq", "inst", "route", "maxSteps", "elapsed", "timeout", "cancelled",
}
ST_FIELDS := [?]string {
	"phase", "bSeq", "bInst", "bRoute", "ordinal", "ticket", "issues", "joins", "status", "verdict",
}

Op :: enum u8 {Init, Reserve, Issue, Join, Settle, Reopen}

Request :: struct {
	run_right, admitted, live, source_match, route_ok, unique, cancelled: bool,
	selected, candidate, seq, inst, route, max_steps, elapsed, timeout:  int,
}

Action :: struct {
	op:                    Op,
	req:                   Request,
	ticket:                int,
	executed:              cd.Status,
	late_cancel, expired:  bool,
}

State :: struct {
	core:    cd.State,
	verdict: string,
}

Expected :: struct {
	phase, status, verdict:                                       string,
	b_seq, b_inst, b_route, ordinal, ticket, issues, joins: int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(row: q.Record, name: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(q.field_value(row, name), int) or_return
	if x < 0 || x > 1000 {return 0, fault("integer outside the model alphabet")}
	return x, nil
}

flag :: proc(row: q.Record, name: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(row, name))
}

status_name :: proc(s: cd.Status) -> string {
	switch s {
	case .None: return "none"
	case .Completed: return "completed"
	case .Failed: return "failed"
	case .Cancelled: return "cancelled"
	case .Timed_Out: return "timed_out"
	}
	return "?"
}

phase_name :: proc(p: cd.Phase) -> string {
	switch p {
	case .Absent: return "absent"
	case .Reserved: return "reserved"
	case .Issued: return "issued"
	case .Joined: return "joined"
	case .Terminal: return "terminal"
	}
	return "?"
}

verdict_name :: proc(v: cd.Verdict) -> string {
	switch v {
	case .Issue: return "Issue"
	case .Denied: return "Denied"
	case .Not_Admitted: return "Not_Admitted"
	case .Stale: return "Stale"
	case .Route: return "Route"
	case .Entry: return "Entry"
	case .Unreserved: return "Unreserved"
	case .Spent: return "Spent"
	case .No_Budget: return "No_Budget"
	case .Cancelled: return "Cancelled"
	case .Expired: return "Expired"
	}
	return "?"
}

decode_request :: proc(row: q.Record) -> (r: Request, err: q.Decode_Error) {
	q.require_exact_fields(row, REQ_FIELDS[:]) or_return
	r.run_right = flag(row, "runRight") or_return
	r.admitted = flag(row, "admitted") or_return
	r.live = flag(row, "live") or_return
	r.source_match = flag(row, "sourceMatch") or_return
	r.route_ok = flag(row, "routeOk") or_return
	r.unique = flag(row, "unique") or_return
	r.cancelled = flag(row, "cancelled") or_return
	r.selected = ranged(row, "selected") or_return
	r.candidate = ranged(row, "candidate") or_return
	r.seq = ranged(row, "seq") or_return
	r.inst = ranged(row, "inst") or_return
	r.route = ranged(row, "route") or_return
	if r.route > int(max(cd.Route)) {return r, fault("route")}
	r.max_steps = ranged(row, "maxSteps") or_return
	r.elapsed = ranged(row, "elapsed") or_return
	r.timeout = ranged(row, "timeout") or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, TOP_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	switch name {
	case "init": out.op = .Init
	case "reserve": out.op = .Reserve
	case "issue": out.op = .Issue
	case "join": out.op = .Join
	case "settle": out.op = .Settle
	case "reopen": out.op = .Reopen
	case: return out, fault("unknown op")
	}
	record := q.expect_record(q.field_value(row, "req")) or_return
	out.req = decode_request(record) or_return
	out.ticket = ranged(row, "ticketArg") or_return
	executed := q.expect_string(q.field_value(row, "executed")) or_return
	known := false
	for s in cd.Status {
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
	e.phase = q.expect_string(q.field_value(st, "phase")) or_return
	e.status = q.expect_string(q.field_value(st, "status")) or_return
	e.verdict = q.expect_string(q.field_value(st, "verdict")) or_return
	e.b_seq = ranged(st, "bSeq") or_return
	e.b_inst = ranged(st, "bInst") or_return
	e.b_route = ranged(st, "bRoute") or_return
	e.ordinal = ranged(st, "ordinal") or_return
	e.ticket = ranged(st, "ticket") or_return
	e.issues = ranged(st, "issues") or_return
	e.joins = ranged(st, "joins") or_return
	return
}

binding_of :: proc(s: ^State, r: Request) -> cd.Binding {
	b := cd.Binding {
		workflow = "w",
		sequence = i64(r.seq),
		step     = "s",
		ordinal  = u32(r.selected),
		node     = "n",
		route    = cd.Route(r.route),
	}
	b.instance[0] = u8(r.inst)
	when MUTANT == "ignored_instance" {
		if s.core.phase != .Absent {b.instance = s.core.binding.instance}
	}
	when MUTANT == "route_reuse" {
		if s.core.phase != .Absent {b.route = s.core.binding.route}
	}
	return b
}

facts_of :: proc(r: Request) -> cd.Facts {
	f := cd.Facts {
		run_right       = r.run_right,
		admitted        = r.admitted,
		live            = r.live,
		source_match    = r.source_match,
		route_approved  = r.route_ok,
		selected_unique = r.unique,
		selected        = u32(r.selected),
		candidate       = u32(r.candidate),
		max_steps       = u32(r.max_steps),
		host_max        = 256,
		plan_max        = 256,
		elapsed_ms      = u64(r.elapsed),
		timeout_ms      = u64(r.timeout),
		cancelled       = r.cancelled,
	}
	when MUTANT == "entry_substitution" {f.candidate = f.selected}
	when MUTANT == "missing_grant" {f.route_approved = true}
	when MUTANT == "deadline_equality" {
		if f.elapsed_ms == f.timeout_ms && f.elapsed_ms > 0 {f.elapsed_ms -= 1}
	}
	return f
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {return false}
	s^ = {verdict = "none"}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Reserve:
		next, ok := cd.reserve(s.core, binding_of(s, a.req), u64(a.ticket))
		s.core = next
		s.verdict = "Reserved" if ok else "Refused"
	case .Issue:
		binding := binding_of(s, a.req)
		current := s.core
		when MUTANT == "second_issue" {
			if current.phase == .Issued {current.phase, current.issues = .Reserved, 0}
		}
		next, verdict := cd.issue(current, binding, facts_of(a.req))
		if verdict == .Issue {
			when MUTANT == "second_issue" {next.issues = s.core.issues + 1}
			s.core = next
		}
		s.verdict = verdict_name(verdict)
	case .Join:
		next, ok := cd.join(s.core, u64(a.ticket))
		s.core = next
		s.verdict = "Joined" if ok else "Refused"
	case .Settle:
		cancelled := a.late_cancel
		when MUTANT == "late_success" {cancelled = false}
		next, ok := cd.settle(s.core, binding_of(s, a.req), u64(a.ticket), a.executed, cancelled, a.expired)
		s.core = next
		s.verdict = "Settled" if ok else "Refused"
	case .Reopen:
		s.verdict = "Reopened"
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	c := s.core
	ok := q.check_field(diffs, "phase", e.phase, phase_name(c.phase))
	ok = q.check_field(diffs, "status", e.status, status_name(c.status)) && ok
	ok = q.check_field(diffs, "verdict", e.verdict, s.verdict) && ok
	ok = q.check_field(diffs, "bSeq", e.b_seq, int(c.binding.sequence)) && ok
	ok = q.check_field(diffs, "bInst", e.b_inst, int(c.binding.instance[0])) && ok
	ok = q.check_field(diffs, "bRoute", e.b_route, int(c.binding.route)) && ok
	ok = q.check_field(diffs, "ordinal", e.ordinal, int(c.binding.ordinal)) && ok
	ok = q.check_field(diffs, "ticket", e.ticket, int(c.ticket)) && ok
	ok = q.check_field(diffs, "issues", e.issues, int(c.issues)) && ok
	ok = q.check_field(diffs, "joins", e.joins, int(c.joins)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init: return "init"
	case .Reserve: return "reserve"
	case .Issue: return "issue"
	case .Join: return "join"
	case .Settle: return "settle"
	case .Reopen: return "reopen"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "callstep",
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
