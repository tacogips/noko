package main

// ITF replay runner for odin/sessionview/graphql_session_views.qnt.
//
// Trace text is untrusted. Names are matched against a static table, integers
// are range checked and nothing from a trace is printed as text. Every step
// drives the production sessionview decisions and the production
// runtimesession wrapper from the decoded inputs alone. Expected state is read
// only in compare. This package imports neither Darwin, runhost, GraphQL nor a
// provider.
//
// A build with -define:VIEWS_MUTANT=NAME applies one targeted fault to the
// arguments the replay hands to production. The replay must then reject a
// trace. Known names are subject, identity, run, operation, stale, secondread
// and failsettle.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sv ".."
import rs "../../runtimesession"

MUTANT :: #config(VIEWS_MUTANT, "")

STATE_VARS := [?]string{"inp", "grant", "identified", "admitted", "denied", "granted", "reads", "viewed", "refused", "failed", "finished"}
INP_FIELDS := [?]string{"op", "grant", "field", "identityOk", "principalOk", "tupleOk", "isQuery", "argsEmpty", "code", "projected"}

Op :: enum u8 {
	Init,
	Identify,
	Check,
	Dispatch,
	Settle,
	Interrupt,
	Finish,
}

Action :: struct {
	op:           Op,
	grant, field: i64,
	code:         i64,
	identity_ok:  bool,
	principal_ok: bool,
	tuple_ok:     bool,
	is_query:     bool,
	args_empty:   bool,
	projected:    bool,
}

Expected :: struct {
	identified, admitted, denied, granted, viewed, refused, failed, finished: bool,
	reads, grant:                                                            i64,
}

State :: struct {
	sess:         rs.Runtime_Session,
	grant:        sv.Grant,
	identified, admitted, denied, granted, viewed, refused, failed, finished: bool,
	reads:        i64,
	read_enabled: bool, // production may_read on the state before the next step
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {
		return "", q.in_field(e, name)
	}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {
		return false, q.in_field(e, name)
	}
	return b, nil
}

get_int :: proc(r: q.Record, name: string) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	return n, nil
}

get_record :: proc(r: q.Record, name: string) -> (v: q.Record, err: q.Decode_Error) {
	rec, e := q.expect_record(q.field_value(r, name))
	if e != nil {
		return nil, q.in_field(e, name)
	}
	return rec, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	switch get_str(inp, "op") or_return {
	case "init":
		act.op = .Init
	case "identify":
		act.op = .Identify
	case "check":
		act.op = .Check
	case "dispatch":
		act.op = .Dispatch
	case "settle":
		act.op = .Settle
	case "interrupt":
		act.op = .Interrupt
	case "finish":
		act.op = .Finish
	case:
		return act, fault("unknown operation")
	}
	act.grant = get_int(inp, "grant") or_return
	act.field = get_int(inp, "field") or_return
	act.code = get_int(inp, "code") or_return
	if act.grant < 1 || act.grant > 3 || act.field < 0 || act.field > 3 || act.code < 0 || act.code > 9 {
		return act, fault("input out of range")
	}
	act.identity_ok = get_bool(inp, "identityOk") or_return
	act.principal_ok = get_bool(inp, "principalOk") or_return
	act.tuple_ok = get_bool(inp, "tupleOk") or_return
	act.is_query = get_bool(inp, "isQuery") or_return
	act.args_empty = get_bool(inp, "argsEmpty") or_return
	act.projected = get_bool(inp, "projected") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.identified = get_bool(row, "identified") or_return
	e.admitted = get_bool(row, "admitted") or_return
	e.denied = get_bool(row, "denied") or_return
	e.granted = get_bool(row, "granted") or_return
	e.viewed = get_bool(row, "viewed") or_return
	e.refused = get_bool(row, "refused") or_return
	e.failed = get_bool(row, "failed") or_return
	e.finished = get_bool(row, "finished") or_return
	e.reads = get_int(row, "reads") or_return
	e.grant = get_int(row, "grant") or_return
	if e.reads < 0 || e.reads > 1 || e.grant < 1 || e.grant > 3 {
		return e, fault("state out of range")
	}
	return
}

// The production read gate on the current state. A mutant may hide the count.
observe_gate :: proc(s: ^State) {
	count := int(s.reads)
	when MUTANT == "secondread" {
		count = 0
	}
	s.read_enabled = sv.may_read(s.admitted && !s.denied && !s.granted, count)
}

// The launch of the one attempt, as the oneshot host drives it before the
// first request.
apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{}
	s.grant = sv.Grant(a.grant)
	rs.rs_init(&s.sess)
	if !rs.rs_prepare(&s.sess, true) || !rs.rs_bind(&s.sess, true) || !rs.rs_begin(&s.sess) {
		return false
	}
	observe_gate(s)
	return rs.rs_invariant(&s.sess)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Identify:
		if s.finished || s.granted {
			return false
		}
		ok := a.identity_ok
		when MUTANT == "identity" {
			ok = true
		}
		_ = rs.rs_identify(&s.sess, ok)
		// Finish clears the session flag, so keep the identification result.
		s.identified = s.sess.base.authenticated
	case .Check:
		if s.finished || s.granted || s.viewed || s.refused || !s.sess.base.authenticated {
			return false
		}
		ctx := sv.Query_Ctx{
			principal_ok = a.principal_ok, tuple_ok = a.tuple_ok, is_query = a.is_query, args_empty = a.args_empty,
			field = sv.grant_field(sv.Grant(a.field)),
		}
		when MUTANT == "subject" {
			ctx.principal_ok = true
		}
		when MUTANT == "run" {
			ctx.tuple_ok = true
		}
		when MUTANT == "operation" {
			ctx.field = sv.grant_field(s.grant)
		}
		ok := sv.admit(s.grant, ctx)
		was_denied := s.denied
		s.denied = s.denied || !ok
		s.admitted = ok && !was_denied
		if s.admitted {
			if !s.sess.base.admitted && !rs.rs_check(&s.sess, true) {
				return false
			}
		} else {
			_ = rs.rs_check(&s.sess, false)
		}
	case .Dispatch:
		if s.finished || !s.read_enabled {
			return false
		}
		if !rs.rs_dispatch(&s.sess) {
			return false
		}
		s.granted = true
		s.reads += 1
	case .Settle:
		if !s.granted || s.finished {
			return false
		}
		code := sv.Code(a.code)
		projected := a.projected
		when MUTANT == "stale" {
			// A superseded or lagging snapshot is treated as confirmed.
			if code == .Stale {
				code = .Ok
			}
		}
		when MUTANT == "failsettle" {
			projected = true
		}
		publication := sv.publication(true, code, projected, int(s.reads))
		s.viewed = publication == .View
		s.refused = publication == .Refusal
		s.failed = publication == .None
		s.granted = false
		if !rs.rs_settle(&s.sess, publication != .None) {
			return false
		}
	case .Interrupt:
		if !s.granted || s.finished {
			return false
		}
		s.granted = false
		s.viewed = false
		s.refused = false
		s.failed = true
		if !rs.rs_settle(&s.sess, false) {
			return false
		}
	case .Finish:
		if s.granted || s.finished {
			return false
		}
		if !rs.rs_finish(&s.sess, true) {
			return false
		}
		s.finished = true
	}
	observe_gate(s)
	return rs.rs_invariant(&s.sess)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "identified", e.identified, s.identified)
	ok = q.check_field(diffs, "admitted", e.admitted, s.admitted) && ok
	ok = q.check_field(diffs, "denied", e.denied, s.denied) && ok
	ok = q.check_field(diffs, "granted", e.granted, s.granted) && ok
	ok = q.check_field(diffs, "viewed", e.viewed, s.viewed) && ok
	ok = q.check_field(diffs, "refused", e.refused, s.refused) && ok
	ok = q.check_field(diffs, "failed", e.failed, s.failed) && ok
	ok = q.check_field(diffs, "finished", e.finished, s.finished) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	ok = q.check_field(diffs, "grant", e.grant, i64(s.grant)) && ok
	// Independent expression of the model guard for the next dispatch.
	enabled := e.admitted && !e.denied && !e.granted && e.reads == 0
	ok = q.check_field(diffs, "readEnabled", enabled, s.read_enabled) && ok
	// The wrapper's read state must agree with the model's settlement.
	want := rs.Read_State.Idle
	if e.granted {
		want = .Granted
	} else if e.viewed || e.refused {
		want = .Succeeded
	} else if e.failed {
		want = .Unavailable
	}
	ok = q.check_field(diffs, "wrapperGranted", want == .Granted, s.sess.read == .Granted) && ok
	ok = q.check_field(diffs, "wrapperSucceeded", want == .Succeeded, s.sess.read == .Succeeded) && ok
	ok = q.check_field(diffs, "wrapperUnavailable", want == .Unavailable, s.sess.read == .Unavailable) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:
		return "init"
	case .Identify:
		return "identify"
	case .Check:
		return "check"
	case .Dispatch:
		return "dispatch"
	case .Settle:
		return "settle"
	case .Interrupt:
		return "interrupt"
	case .Finish:
		return "finish"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "graphqlsessionviews",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
