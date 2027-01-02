package main

// ITF replay runner for odin/sessionsnapshot/graphql_session_snapshot.qnt.
//
// Trace text is untrusted. Names are matched against a static table, integers
// are range checked and nothing from a trace is printed as text. Every step
// drives the production sessionsnapshot decisions and the production
// runtimesession lifecycle from the decoded inputs alone. Expected state is
// read only in compare. This package imports neither Darwin, runhost, GraphQL
// nor a provider.
//
// A build with -define:SNAPSHOT_MUTANT=NAME applies one targeted fault to the
// arguments the replay hands to production. `id` drops the ID equality and
// `cancel` projects cancellation as completed. The replay must reject a trace.

import "core:os"
import "core:mem"
import q "../../../vendor/raven/quint-odin"
import ss ".."
import rs "../../runtimesession"

MUTANT :: #config(SNAPSHOT_MUTANT, "")

FROZEN :: 7

STATE_VARS := [?]string{"inp", "borrowed", "identified", "admitted", "denied", "granted", "reads", "outcome", "returnedId", "causeNo", "projectDone", "projected", "status", "published", "reason", "failed", "retired"}
INP_FIELDS := [?]string{"op", "identityOk", "principalOk", "ownerOk", "rootOk", "grantOk", "isQuery", "fieldOk", "argCount", "argIsString", "arg", "answer", "answerId", "cause", "live"}

Op :: enum u8 {
	Init,
	Reserve,
	Identify,
	Plan,
	Skip,
	Dispatch,
	Answer,
	Project,
	Settle,
	Interrupt,
	Retire,
}

OP_NAMES := [Op]string{
	.Init = "init", .Reserve = "reserve", .Identify = "identify", .Plan = "plan", .Skip = "skip",
	.Dispatch = "dispatch", .Answer = "answer", .Project = "project", .Settle = "settle",
	.Interrupt = "interrupt", .Retire = "retire",
}

Action :: struct {
	op:                                                                      Op,
	identity_ok, principal_ok, owner_ok, root_ok, grant_ok, is_query:       bool,
	field_ok, arg_is_string, live:                                           bool,
	arg_count, arg, answer, answer_id, cause:                                i64,
}

Expected :: struct {
	borrowed, identified, admitted, denied, granted, project_done, projected, published, failed, retired: bool,
	reads, outcome, returned_id, cause:                                                                   i64,
	status, reason:                                                                                       string,
}

State :: struct {
	sess:                                  rs.Runtime_Session,
	identified, admitted, denied:          bool,
	project_done, projected, published:    bool,
	failed, retired:                       bool,
	reads, returned_id, cause:             i64,
	answered:                              bool,
	outcome:                               ss.Outcome,
	status, reason:                        string, // static names only
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_int :: proc(r: q.Record, name: string, low, high: i64) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	if n < low || n > high {
		return 0, fault("integer out of range")
	}
	return n, nil
}

// Map trace text to one static name. Unknown text is a decode fault.
get_name :: proc(r: q.Record, name: string, allowed: []string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	for candidate in allowed {
		if s == candidate {
			return candidate, nil
		}
	}
	return "", fault("unknown name")
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp, rec_err := q.expect_record(q.field_value(row, "inp"))
	if rec_err != nil {
		return act, q.in_field(rec_err, "inp")
	}
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op_text, op_err := q.expect_string(q.field_value(inp, "op"))
	if op_err != nil {
		return act, q.in_field(op_err, "op")
	}
	found := false
	for name, op in OP_NAMES {
		if name == op_text {
			act.op, found = op, true
		}
	}
	if !found {
		return act, fault("unknown operation")
	}
	act.identity_ok = get_bool(inp, "identityOk") or_return
	act.principal_ok = get_bool(inp, "principalOk") or_return
	act.owner_ok = get_bool(inp, "ownerOk") or_return
	act.root_ok = get_bool(inp, "rootOk") or_return
	act.grant_ok = get_bool(inp, "grantOk") or_return
	act.is_query = get_bool(inp, "isQuery") or_return
	act.field_ok = get_bool(inp, "fieldOk") or_return
	act.arg_is_string = get_bool(inp, "argIsString") or_return
	act.live = get_bool(inp, "live") or_return
	act.arg_count = get_int(inp, "argCount", 0, 2) or_return
	act.arg = get_int(inp, "arg", 0, 8) or_return
	act.answer = get_int(inp, "answer", 0, 3) or_return
	act.answer_id = get_int(inp, "answerId", 0, 8) or_return
	act.cause = get_int(inp, "cause", 0, 10) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.borrowed = get_bool(row, "borrowed") or_return
	e.identified = get_bool(row, "identified") or_return
	e.admitted = get_bool(row, "admitted") or_return
	e.denied = get_bool(row, "denied") or_return
	e.granted = get_bool(row, "granted") or_return
	e.project_done = get_bool(row, "projectDone") or_return
	e.projected = get_bool(row, "projected") or_return
	e.published = get_bool(row, "published") or_return
	e.failed = get_bool(row, "failed") or_return
	e.retired = get_bool(row, "retired") or_return
	e.reads = get_int(row, "reads", 0, 1) or_return
	e.outcome = get_int(row, "outcome", 0, 3) or_return
	e.returned_id = get_int(row, "returnedId", 0, 8) or_return
	e.cause = get_int(row, "causeNo", 0, 10) or_return
	e.status = get_name(row, "status", {"unset", "null", "completed", "cancelled", "failed"}) or_return
	e.reason = get_name(row, "reason", {"none", "FORBIDDEN", "UNAVAILABLE", ss.NOT_FOUND_CODE, ss.STORE_ERROR_CODE}) or_return
	return
}

id_text :: proc(n: i64) -> string {
	return "7" if n == FROZEN else "8"
}

outcome_of :: proc(answer: i64) -> ss.Outcome {
	switch answer {
	case 1: return .Confirmed
	case 2: return .Missing
	}
	return .Failed
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{status = "unset", reason = "none"}
	rs.rs_init(&s.sess)
	if !rs.rs_prepare(&s.sess, true) || !rs.rs_bind(&s.sess, true) {
		return false
	}
	return rs.rs_invariant(&s.sess)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Reserve:
		if !rs.rs_begin(&s.sess) {
			return false
		}
	case .Identify:
		_ = rs.rs_identify(&s.sess, a.identity_ok)
		s.identified = s.sess.base.authenticated
	case .Plan:
		if !s.sess.base.borrow || s.reads != 0 {
			return false
		}
		ctx := ss.Query_Ctx{
			principal_ok = a.principal_ok,
			session_ok = s.sess.base.authenticated,
			reservation_ok = s.sess.base.borrow,
			owner_ok = a.owner_ok,
			root_ok = a.root_ok,
			grant_ok = a.grant_ok,
			is_query = a.is_query,
			field = ss.FIELD if a.field_ok else "sessionStatus",
			arg_count = int(a.arg_count),
			arg_name = ss.ARGUMENT,
			arg_is_string = a.arg_is_string,
			arg = id_text(a.arg),
		}
		when MUTANT == "id" {
			ctx.arg = id_text(FROZEN)
		}
		ok := ss.admit(id_text(FROZEN), ctx)
		was_denied := s.denied
		s.denied = was_denied || !ok
		s.admitted = ok && !was_denied
		if s.denied {
			s.reason = "FORBIDDEN"
		}
		if s.admitted {
			if !s.sess.base.admitted && !rs.rs_check(&s.sess, true) {
				return false
			}
		} else {
			_ = rs.rs_check(&s.sess, false)
		}
	case .Skip:
		if !s.sess.base.borrow || !s.admitted {
			return false
		}
	case .Dispatch:
		if !ss.may_dispatch(s.admitted && !s.denied, int(s.reads)) || !rs.rs_dispatch(&s.sess) {
			return false
		}
		s.reads += 1
	case .Answer:
		if s.sess.read != .Granted || s.answered {
			return false
		}
		s.answered = true
		s.outcome = outcome_of(a.answer)
		s.returned_id = a.answer_id
		s.cause = a.cause
	case .Project:
		if s.sess.read != .Granted || !s.answered || s.project_done {
			return false
		}
		cause := ss.Cause(s.cause)
		when MUTANT == "cancel" {
			if cause == .Cancelled {
				cause = .Succeeded
			}
		}
		name, known := ss.status_name(cause)
		s.project_done = true
		s.projected = a.live && known && s.outcome == .Confirmed && s.returned_id == FROZEN
		if s.projected {
			s.status = name if len(name) != 0 else "null"
		}
	case .Settle:
		if s.sess.read != .Granted || !s.project_done {
			return false
		}
		// A late failure is a session that died during the read.
		if !a.live && !rs.rs_hard_exit(&s.sess) {
			return false
		}
		settled := rs.rs_settle(&s.sess, s.projected)
		s.published = ss.publishes(settled, s.outcome, s.returned_id == FROZEN, s.projected, int(s.reads))
		s.failed = !s.published
		s.reason = "none"
		if !s.published {
			s.status = "unset"
			s.reason = ss.failure_code(s.outcome)
			if len(s.reason) == 0 {
				s.reason = "UNAVAILABLE"
			}
		}
	case .Interrupt:
		if !rs.rs_settle(&s.sess, false) {
			return false
		}
		s.published = false
		s.failed = true
		s.status = "unset"
		s.reason = "UNAVAILABLE"
	case .Retire:
		if !rs.rs_finish(&s.sess, true) {
			return false
		}
		s.retired = true
	}
	return rs.rs_invariant(&s.sess)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "borrowed", e.borrowed, s.sess.base.borrow)
	ok = q.check_field(diffs, "identified", e.identified, s.identified) && ok
	ok = q.check_field(diffs, "admitted", e.admitted, s.admitted) && ok
	ok = q.check_field(diffs, "denied", e.denied, s.denied) && ok
	ok = q.check_field(diffs, "granted", e.granted, s.sess.read == .Granted) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	ok = q.check_field(diffs, "dispatches", e.reads, i64(s.sess.base.dispatches)) && ok
	outcome: i64 = 0
	if s.answered {
		switch s.outcome {
		case .Confirmed: outcome = 1
		case .Missing: outcome = 2
		case .Failed: outcome = 3
		}
	}
	ok = q.check_field(diffs, "outcome", e.outcome, outcome) && ok
	ok = q.check_field(diffs, "returnedId", e.returned_id, s.returned_id) && ok
	ok = q.check_field(diffs, "causeNo", e.cause, s.cause) && ok
	ok = q.check_field(diffs, "projectDone", e.project_done, s.project_done) && ok
	ok = q.check_field(diffs, "projected", e.projected, s.projected) && ok
	ok = q.check_field(diffs, "status", e.status, s.status) && ok
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "failed", e.failed, s.failed) && ok
	ok = q.check_field(diffs, "retired", e.retired, s.retired) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return OP_NAMES[a.op]
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "graphqlsessionsnapshot",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
