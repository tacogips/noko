package main

// ITF replay runner for odin/workgraph/workgraph.qnt.
//
// Trace text is untrusted data. Every operation name and phase decodes to an
// enum and every integer is range-checked against the model alphabet. An
// unknown name or an out-of-range value is a decode fault with a fixed message.
//
// Applying an action calls the production predicates of odin/workgraph and the
// production wrapper procedures rs_* with decoded inputs only. Actual
// observables come from the production state. Expected fields are decoded on
// their own, compared and never written into the state.
//
// The isolated mutant controls build this runner with -define:WG_MUTANT=NAME
// where NAME is foreign, root, second_read or seven. Replaying a witness
// through a mutant must diverge at the named step.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import flowapi "../../flowapi"
import rs "../../runtimesession"
import wg ".."

STATE_VARS := [?]string {
	"op", "inOk", "inQ", "inR", "inTotal", "accepted", "phase", "used", "serviceOwned", "listenerOwned",
	"borrow", "authenticated", "admitted", "stop", "releaseEvents", "dispatches", "readState",
	"reads", "total", "shown", "truncated",
}

MAX_USED :: 4
MAX_EVENTS :: 8
MAX_ROWS :: 1000000
MUTANT :: #config(WG_MUTANT, "")

Op :: enum u8 {
	Init,
	Prepare,
	Bind,
	Begin,
	Identify,
	Authorize,
	Dispatch,
	Read,
	Settle,
	Finish,
	Stop,
	Release,
	Hard_Exit,
}

State :: struct {
	sess:      rs.Runtime_Session,
	accepted:  bool,
	reads:     int,
	total:     int,
	shown:     int,
	truncated: bool,
}

Action :: struct {
	op:    Op,
	ok:    bool,
	q, r:  bool,
	total: int,
}

Expected :: struct {
	accepted:       bool,
	phase:          flowapi.Phase,
	used:           int,
	service_owned:  bool,
	listener_owned: bool,
	borrow:         bool,
	authenticated:  bool,
	admitted:       bool,
	stop:           bool,
	release_events: int,
	dispatches:     int,
	read:           rs.Read_State,
	reads:          int,
	total:          int,
	shown:          int,
	truncated:      bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault(detail) }
	return x, nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init":      return .Init, true
	case "prepare":   return .Prepare, true
	case "bind":      return .Bind, true
	case "begin":     return .Begin, true
	case "identify":  return .Identify, true
	case "authorize": return .Authorize, true
	case "dispatch":  return .Dispatch, true
	case "read":      return .Read, true
	case "settle":    return .Settle, true
	case "finish":    return .Finish, true
	case "stop":      return .Stop, true
	case "release":   return .Release, true
	case "hardExit":  return .Hard_Exit, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil { return {}, e }
	name, e_op := q.expect_string(q.field_value(row, "op"))
	if e_op != nil { return {}, q.in_field(e_op, "op") }
	op, known := decode_op(name)
	if !known { return {}, fault("unknown op") }
	ok, e_ok := q.expect_bool(q.field_value(row, "inOk"))
	if e_ok != nil { return {}, q.in_field(e_ok, "inOk") }
	in_q, e_q := q.expect_bool(q.field_value(row, "inQ"))
	if e_q != nil { return {}, q.in_field(e_q, "inQ") }
	in_r, e_r := q.expect_bool(q.field_value(row, "inR"))
	if e_r != nil { return {}, q.in_field(e_r, "inR") }
	n, e_n := ranged(q.field_value(row, "inTotal"), 0, MAX_ROWS, "row count outside the model alphabet")
	if e_n != nil { return {}, q.in_field(e_n, "inTotal") }
	switch op {
	case .Init, .Begin, .Stop, .Release, .Hard_Exit, .Read:
		if ok { return {}, fault("action carries an input it does not take") }
	case .Prepare, .Bind, .Identify, .Settle, .Finish, .Dispatch, .Authorize:
	}
	if (in_q || in_r) && op != .Authorize { return {}, fault("action carries an input it does not take") }
	if n != 0 && op != .Read { return {}, fault("action carries an input it does not take") }
	return Action{op = op, ok = ok, q = in_q, r = in_r, total = n}, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	phase := q.expect_string(q.field_value(row, "phase")) or_return
	ok: bool
	r.phase, ok = reflect.enum_from_name(flowapi.Phase, phase)
	if !ok { return r, fault("unknown phase") }
	r.used = ranged(q.field_value(row, "used"), 0, MAX_USED, "attempt count outside the model alphabet") or_return
	r.service_owned = q.expect_bool(q.field_value(row, "serviceOwned")) or_return
	r.listener_owned = q.expect_bool(q.field_value(row, "listenerOwned")) or_return
	r.borrow = q.expect_bool(q.field_value(row, "borrow")) or_return
	r.authenticated = q.expect_bool(q.field_value(row, "authenticated")) or_return
	r.admitted = q.expect_bool(q.field_value(row, "admitted")) or_return
	r.stop = q.expect_bool(q.field_value(row, "stop")) or_return
	r.release_events = ranged(q.field_value(row, "releaseEvents"), 0, MAX_EVENTS, "event count outside the model alphabet") or_return
	r.dispatches = ranged(q.field_value(row, "dispatches"), 0, MAX_EVENTS, "dispatch count outside the model alphabet") or_return
	read := q.expect_string(q.field_value(row, "readState")) or_return
	r.read, ok = reflect.enum_from_name(rs.Read_State, read)
	if !ok { return r, fault("unknown read state") }
	r.reads = ranged(q.field_value(row, "reads"), 0, MAX_EVENTS, "read count outside the model alphabet") or_return
	r.total = ranged(q.field_value(row, "total"), 0, MAX_ROWS, "row count outside the model alphabet") or_return
	r.shown = ranged(q.field_value(row, "shown"), 0, MAX_ROWS, "shown count outside the model alphabet") or_return
	r.truncated = q.expect_bool(q.field_value(row, "truncated")) or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s^ = {}
	rs.rs_init(&s.sess)
	s.accepted = true
	return true
}

// The production admission predicate, with the isolated mutants of the controls.
admit :: proc(p, query, root: bool) -> bool {
	when MUTANT == "foreign" {
		return wg.admit(true, query, root)
	} else when MUTANT == "root" {
		return wg.admit(p, query, true)
	} else {
		return wg.admit(p, query, root)
	}
}

// The production read grant. The model's scope input is the launch scope, and
// identity and query root hold for any request that was admitted.
dispatch :: proc(sess: ^rs.Runtime_Session, scope: bool) -> bool {
	b := &sess.base
	if !wg.grant(scope, b.authenticated, b.admitted, b.admitted, b.borrow, b.dispatches) { return false }
	return rs.rs_dispatch(sess)
}

// The resolver's single list read after a granted dispatch.
read :: proc(s: ^State, total: int) -> bool {
	when MUTANT == "second_read" {
		if s.sess.read != .Granted || !s.sess.base.borrow { return false }
	} else {
		if s.sess.read != .Granted || !s.sess.base.borrow || s.reads != 0 { return false }
	}
	s.reads += 1
	p := wg.prefix(total)
	s.total, s.shown, s.truncated = p.total, p.shown, p.truncated
	when MUTANT == "seven" {
		if total > wg.ROW_LIMIT { s.shown = wg.ROW_LIMIT + 1 }
		s.truncated = total > wg.ROW_LIMIT + 1
	}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	sess := &s.sess
	switch action.op {
	case .Init:
		return false
	case .Prepare:   s.accepted = rs.rs_prepare(sess, action.ok)
	case .Bind:      s.accepted = rs.rs_bind(sess, action.ok)
	case .Begin:     s.accepted = rs.rs_begin(sess)
	case .Identify:  s.accepted = rs.rs_identify(sess, action.ok)
	case .Authorize: s.accepted = rs.rs_check(sess, admit(action.ok, action.q, action.r))
	case .Dispatch:  s.accepted = dispatch(sess, action.ok)
	case .Read:      s.accepted = read(s, action.total)
	case .Settle:    s.accepted = rs.rs_settle(sess, action.ok)
	case .Finish:    s.accepted = rs.rs_finish(sess, action.ok)
	case .Stop:      s.accepted = rs.rs_stop(sess)
	case .Release:   s.accepted = rs.rs_release(sess)
	case .Hard_Exit: s.accepted = rs.rs_hard_exit(sess)
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	x := &s.sess.base
	ok := q.check_field(diffs, "accepted", expected.accepted, s.accepted)
	ok = q.check_field(diffs, "phase", expected.phase, x.phase) && ok
	ok = q.check_field(diffs, "used", expected.used, int(x.used)) && ok
	ok = q.check_field(diffs, "serviceOwned", expected.service_owned, x.service_owned) && ok
	ok = q.check_field(diffs, "listenerOwned", expected.listener_owned, x.listener_owned) && ok
	ok = q.check_field(diffs, "borrow", expected.borrow, x.borrow) && ok
	ok = q.check_field(diffs, "authenticated", expected.authenticated, x.authenticated) && ok
	ok = q.check_field(diffs, "admitted", expected.admitted, x.admitted) && ok
	ok = q.check_field(diffs, "stop", expected.stop, x.stop) && ok
	ok = q.check_field(diffs, "releaseEvents", expected.release_events, x.release_events) && ok
	ok = q.check_field(diffs, "dispatches", expected.dispatches, x.dispatches) && ok
	ok = q.check_field(diffs, "readState", expected.read, s.sess.read) && ok
	ok = q.check_field(diffs, "reads", expected.reads, s.reads) && ok
	ok = q.check_field(diffs, "total", expected.total, s.total) && ok
	ok = q.check_field(diffs, "shown", expected.shown, s.shown) && ok
	ok = q.check_field(diffs, "truncated", expected.truncated, s.truncated) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init:      return "init"
	case .Prepare:   return "prepare"
	case .Bind:      return "bind"
	case .Begin:     return "begin"
	case .Identify:  return "identify"
	case .Authorize: return "authorize"
	case .Dispatch:  return "dispatch"
	case .Read:      return "read"
	case .Settle:    return "settle"
	case .Finish:    return "finish"
	case .Stop:      return "stop"
	case .Release:   return "release"
	case .Hard_Exit: return "hardExit"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "workgraph",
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
