package main

// ITF replay runner for odin/modelquery/graphql_models.qnt.
//
// Trace text is untrusted. Names are matched against a static table and
// nothing from a trace is printed as text. Every step drives the production
// modelquery decisions and the production runtimesession wrapper from the
// decoded inputs alone. Expected state is read only in compare.
//
// A build with -define:MODELS_MUTANT=NAME applies one targeted fault to the
// arguments the replay hands to production. The replay must then reject a
// trace. Known names are identity, secondgrant, publishfail and revive.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import modelquery ".."
import rs "../../runtimesession"

MUTANT :: #config(MODELS_MUTANT, "")

STATE_VARS := [?]string{"inp", "identified", "admitted", "denied", "granted", "reads", "published", "failed", "finished"}
INP_FIELDS := [?]string{"op", "identityOk", "principalOk", "fieldOk", "noArgs", "readOk", "projected"}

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
	op:          Op,
	identity_ok: bool,
	principal_ok: bool,
	field_ok:    bool,
	no_args:     bool,
	read_ok:     bool,
	projected:   bool,
}

Expected :: struct {
	identified, admitted, denied, granted, published, failed, finished: bool,
	reads: i64,
}

State :: struct {
	sess:         rs.Runtime_Session,
	identified, admitted, denied, granted, published, failed, finished: bool,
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
	act.identity_ok = get_bool(inp, "identityOk") or_return
	act.principal_ok = get_bool(inp, "principalOk") or_return
	act.field_ok = get_bool(inp, "fieldOk") or_return
	act.no_args = get_bool(inp, "noArgs") or_return
	act.read_ok = get_bool(inp, "readOk") or_return
	act.projected = get_bool(inp, "projected") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.identified = get_bool(row, "identified") or_return
	e.admitted = get_bool(row, "admitted") or_return
	e.denied = get_bool(row, "denied") or_return
	e.granted = get_bool(row, "granted") or_return
	e.published = get_bool(row, "published") or_return
	e.failed = get_bool(row, "failed") or_return
	e.finished = get_bool(row, "finished") or_return
	e.reads = get_int(row, "reads") or_return
	if e.reads < 0 || e.reads > 1 {
		return e, fault("reads out of range")
	}
	return
}

// The production read gate on the current state. A mutant may hide the count.
observe_gate :: proc(s: ^State) {
	count := int(s.reads)
	when MUTANT == "secondgrant" {
		count = 0
	}
	s.read_enabled = modelquery.may_read(s.admitted && !s.denied && !s.granted, count)
}

// The launch of the one attempt, as the oneshot host drives it before the
// first request.
apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{}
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
		if s.finished || s.granted || s.published || !s.sess.base.authenticated {
			return false
		}
		ctx := modelquery.Query_Ctx{a.principal_ok, true, a.field_ok, a.no_args}
		ok := modelquery.admit(ctx)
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
		read_ok := a.read_ok
		when MUTANT == "publishfail" {
			read_ok = true
		}
		s.published = modelquery.may_publish(true, read_ok, a.projected, int(s.reads))
		when MUTANT == "publishfail" {
			if !a.read_ok && !a.projected {
				s.published = true
			}
		}
		s.failed = !s.published
		s.granted = false
		if !rs.rs_settle(&s.sess, s.published) {
			return false
		}
	case .Interrupt:
		if !s.granted || s.finished {
			return false
		}
		when MUTANT != "revive" {
			s.granted = false
		}
		s.published = false
		s.failed = true
		if !rs.rs_settle(&s.sess, false) {
			return false
		}
	case .Finish:
		finish := Action{.Finish, true, true, true, true, false, false}
		if s.granted || a != finish {
			return false
		}
		if s.finished {
			return rs.rs_invariant(&s.sess)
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
	ok = q.check_field(diffs, "published", e.published, s.published) && ok
	ok = q.check_field(diffs, "failed", e.failed, s.failed) && ok
	ok = q.check_field(diffs, "finished", e.finished, s.finished) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	// Independent expression of the model guard for the next dispatch.
	enabled := e.admitted && !e.denied && !e.granted && e.reads == 0
	ok = q.check_field(diffs, "readEnabled", enabled, s.read_enabled) && ok
	// The wrapper's read state must agree with the model's settlement.
	want := rs.Read_State.Idle
	if e.granted {
		want = .Granted
	} else if e.published {
		want = .Succeeded
	} else if e.failed {
		want = .Unavailable
	}
	ok = q.check_field(diffs, "granted", want == .Granted, s.sess.read == .Granted) && ok
	ok = q.check_field(diffs, "published", want == .Succeeded, s.sess.read == .Succeeded) && ok
	ok = q.check_field(diffs, "failed", want == .Unavailable, s.sess.read == .Unavailable) && ok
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
		name            = "graphqlmodels",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
