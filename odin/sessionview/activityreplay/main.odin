package main

// ITF replay runner for odin/sessionview/session_activity.qnt.
//
// Trace text is untrusted. Names are matched against a static table and
// integers are range checked. Every step drives the production sessionview
// decisions and the production runtimesession wrapper from the decoded inputs
// alone. Expected state is read only in compare. This package imports neither
// Darwin, runhost, GraphQL nor a provider.
//
// A build with -define:ACTIVITY_MUTANT=NAME applies one targeted fault to what
// the replay hands to production. The replay must then reject a trace. Known
// names are lastarrival, strict, future, zero, premature, stale and grant.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sv ".."
import rs "../../runtimesession"

MUTANT :: #config(ACTIVITY_MUTANT, "")

STATE_VARS := [?]string{"inp", "st"}
INP_FIELDS := [?]string{"op", "grant", "field", "ms", "accepted", "principalOk", "tupleOk", "isQuery", "argsOk", "code", "now", "projected"}
ST_FIELDS := [?]string{"grant", "pending", "committed", "snapshot", "admitted", "denied", "revoked", "granted", "reads", "code", "now", "result", "age", "activity"}

TIME_LIMIT :: 1_000_000

Op :: enum u8 {
	Init,
	Observe,
	Commit,
	Failed_Commit,
	Reopen,
	Check,
	Read,
	Revoke,
	Settle,
}

Action :: struct {
	op:           Op,
	grant, field: i64,
	ms, code:     i64,
	now:          i64,
	accepted:     bool,
	principal_ok: bool,
	tuple_ok:     bool,
	is_query:     bool,
	args_ok:      bool,
	projected:    bool,
}

Expected :: struct {
	grant, pending, committed, snapshot, reads, code, now, result, age, activity: i64,
	admitted, denied, revoked, granted:                                           bool,
}

State :: struct {
	sess:                               rs.Runtime_Session,
	grant:                              sv.Activity_Grant,
	pending, committed, snapshot, now:  sv.Event_Time,
	admitted, denied, revoked, granted: bool,
	reads, result, age, activity:       i64,
	code:                               sv.Code,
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

get_int :: proc(r: q.Record, name: string, low, high: i64) -> (v: i64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {
		return 0, q.in_field(e, name)
	}
	if n < low || n > high {
		return 0, fault("value out of range")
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

op_of :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init": return .Init, true
	case "observe": return .Observe, true
	case "commit": return .Commit, true
	case "failedCommit": return .Failed_Commit, true
	case "reopen": return .Reopen, true
	case "check": return .Check, true
	case "read": return .Read, true
	case "revoke": return .Revoke, true
	case "settle": return .Settle, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := get_record(row, "inp") or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	name := get_str(inp, "op") or_return
	op, known := op_of(name)
	if !known {
		return act, fault("unknown operation")
	}
	act.op = op
	act.grant = get_int(inp, "grant", 1, 2) or_return
	act.field = get_int(inp, "field", 0, 2) or_return
	act.ms = get_int(inp, "ms", 0, TIME_LIMIT) or_return
	act.code = get_int(inp, "code", 0, 9) or_return
	act.now = get_int(inp, "now", -1, TIME_LIMIT) or_return
	act.accepted = get_bool(inp, "accepted") or_return
	act.principal_ok = get_bool(inp, "principalOk") or_return
	act.tuple_ok = get_bool(inp, "tupleOk") or_return
	act.is_query = get_bool(inp, "isQuery") or_return
	act.args_ok = get_bool(inp, "argsOk") or_return
	act.projected = get_bool(inp, "projected") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	s := get_record(row, "st") or_return
	q.require_exact_fields(s, ST_FIELDS[:]) or_return
	e.grant = get_int(s, "grant", 1, 2) or_return
	e.pending = get_int(s, "pending", -1, TIME_LIMIT) or_return
	e.committed = get_int(s, "committed", -1, TIME_LIMIT) or_return
	e.snapshot = get_int(s, "snapshot", -1, TIME_LIMIT) or_return
	e.reads = get_int(s, "reads", 0, 1) or_return
	e.code = get_int(s, "code", 0, 9) or_return
	e.now = get_int(s, "now", -1, TIME_LIMIT) or_return
	e.result = get_int(s, "result", 0, 3) or_return
	e.age = get_int(s, "age", -1, TIME_LIMIT) or_return
	e.activity = get_int(s, "activity", 0, 3) or_return
	e.admitted = get_bool(s, "admitted") or_return
	e.denied = get_bool(s, "denied") or_return
	e.revoked = get_bool(s, "revoked") or_return
	e.granted = get_bool(s, "granted") or_return
	return
}

time_of :: proc(v: i64) -> sv.Event_Time {
	if v < 0 {
		return {}
	}
	return sv.event_time_of(u64(v))
}

int_of :: proc(t: sv.Event_Time) -> i64 {
	return i64(t.ms) if t.present else -1
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {
		return false
	}
	s^ = State{}
	s.grant = sv.Activity_Grant(a.grant)
	s.age = -1
	rs.rs_init(&s.sess)
	if !rs.rs_prepare(&s.sess, true) || !rs.rs_bind(&s.sess, true) || !rs.rs_begin(&s.sess) || !rs.rs_identify(&s.sess, true) {
		return false
	}
	return rs.rs_invariant(&s.sess)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Observe:
		if !a.accepted {
			break
		}
		at := time_of(a.ms)
		when MUTANT == "zero" {
			if a.ms == 0 {
				at = {}
			}
		}
		when MUTANT == "lastarrival" {
			s.pending = at
		} else {
			s.pending = sv.fold_event_time(s.pending, at)
		}
	case .Commit:
		s.committed = sv.fold_event_time(s.committed, s.pending)
		s.pending = {}
	case .Failed_Commit:
	case .Reopen:
		s.pending = {}
	case .Check:
		if s.granted || s.result != 0 || s.revoked {
			return false
		}
		ctx := sv.Activity_Ctx{
			principal_ok = a.principal_ok, tuple_ok = a.tuple_ok, is_query = a.is_query, args_ok = a.args_ok,
			field = sv.activity_field(sv.Activity_Grant(a.field)),
		}
		when MUTANT == "grant" {
			ctx.field = sv.activity_field(s.grant)
		}
		ok := sv.activity_admit(s.grant, ctx)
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
	case .Read:
		if !sv.may_read(s.admitted && !s.denied && !s.revoked && !s.granted, int(s.reads)) || !rs.rs_dispatch(&s.sess) {
			return false
		}
		s.granted = true
		s.reads += 1
		s.code = sv.Code(a.code)
		s.now = time_of(a.now)
		s.snapshot = s.committed
		when MUTANT == "premature" {
			s.snapshot = sv.fold_event_time(s.committed, s.pending)
		}
	case .Revoke:
		if s.revoked || !rs.rs_hard_exit(&s.sess) {
			return false
		}
		s.revoked = true
		s.admitted = false
	case .Settle:
		if !s.granted {
			return false
		}
		s.granted = false
		settled := rs.rs_settle(&s.sess, a.projected)
		code := s.code
		when MUTANT == "stale" {
			if code == .Stale {
				code = .Ok
			}
		}
		publication := sv.activity_publication(s.grant, settled, code, a.projected, int(s.reads))
		s.result = 3
		s.age = -1
		s.activity = i64(sv.Activity.Unknown)
		switch publication {
		case .None:
		case .Refusal:
			s.result = 2
		case .View:
			s.result = 1
			now := s.now
			when MUTANT == "future" {
				if s.snapshot.present && now.present && s.snapshot.ms > now.ms {
					now = {}
				}
			}
			age, known := sv.event_age(s.snapshot, now)
			s.age = i64(age) if known else -1
			classified := age
			when MUTANT == "strict" {
				if classified > 0 {
					classified += 1
				}
			}
			s.activity = i64(sv.activity_of(classified, known))
		}
	}
	return rs.rs_invariant(&s.sess)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "grant", e.grant, i64(s.grant))
	ok = q.check_field(diffs, "pending", e.pending, int_of(s.pending)) && ok
	ok = q.check_field(diffs, "committed", e.committed, int_of(s.committed)) && ok
	ok = q.check_field(diffs, "snapshot", e.snapshot, int_of(s.snapshot)) && ok
	ok = q.check_field(diffs, "admitted", e.admitted, s.admitted) && ok
	ok = q.check_field(diffs, "denied", e.denied, s.denied) && ok
	ok = q.check_field(diffs, "revoked", e.revoked, s.revoked) && ok
	ok = q.check_field(diffs, "granted", e.granted, s.granted) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	ok = q.check_field(diffs, "code", e.code, i64(s.code)) && ok
	ok = q.check_field(diffs, "now", e.now, int_of(s.now)) && ok
	ok = q.check_field(diffs, "result", e.result, s.result) && ok
	ok = q.check_field(diffs, "age", e.age, s.age) && ok
	ok = q.check_field(diffs, "activity", e.activity, s.activity) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init: return "init"
	case .Observe: return "observe"
	case .Commit: return "commit"
	case .Failed_Commit: return "failedCommit"
	case .Reopen: return "reopen"
	case .Check: return "check"
	case .Read: return "read"
	case .Revoke: return "revoke"
	case .Settle: return "settle"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "sessionactivity",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
