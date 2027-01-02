package main

// ITF replay runner for odin/flowapi/flowapi.qnt.
//
// Trace text is untrusted data. Every operation name is decoded to an enum and
// every integer is range-checked against the model alphabet (capacity 1..2,
// at most 4 attempts and 8 events); an unknown name or out-of-range value is a
// decode fault with a fixed message, so a marker string never reaches a
// diagnostic or production code.
//
// Applying an action calls the production session transitions with decoded
// inputs only. Actual observables come from the production Session. Expected
// fields are decoded on their own, compared, and never written into the state.
// The replay performs no I/O of its own besides reading traces.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import flowapi ".."

STATE_VARS := [?]string {
	"op", "inOk", "accepted", "phase", "cap", "used", "serviceOwned", "listenerOwned",
	"borrow", "authenticated", "admitted", "stop", "releaseEvents", "dispatches",
}

MAX_CAP :: 2
MAX_USED :: 4
MAX_EVENTS :: 8

Op :: enum u8 {
	Init,
	Prepare,
	Bind,
	Begin,
	Identify,
	Check,
	Dispatch,
	Finish,
	Stop,
	Release,
	Hard_Exit,
}

State :: struct {
	sess:     flowapi.Session,
	accepted: bool, // the result of the last production call
}

Action :: struct {
	op:  Op,
	ok:  bool,
	cap: int, // meaningful for Init
}

Expected :: struct {
	accepted:       bool,
	phase:          flowapi.Phase,
	cap:            int,
	used:           int,
	service_owned:  bool,
	listener_owned: bool,
	borrow:         bool,
	authenticated:  bool,
	admitted:       bool,
	stop:           bool,
	release_events: int,
	dispatches:     int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// A model integer in lo..=hi.
ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault(detail) }
	return x, nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init":     return .Init, true
	case "prepare":  return .Prepare, true
	case "bind":     return .Bind, true
	case "begin":    return .Begin, true
	case "identify": return .Identify, true
	case "check":    return .Check, true
	case "dispatch": return .Dispatch, true
	case "finish":   return .Finish, true
	case "stop":     return .Stop, true
	case "release":  return .Release, true
	case "hardExit": return .Hard_Exit, true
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
	slots, e_cap := ranged(q.field_value(row, "cap"), 1, MAX_CAP, "capacity outside the model alphabet")
	if e_cap != nil { return {}, q.in_field(e_cap, "cap") }
	switch op {
	case .Init, .Begin, .Dispatch, .Stop, .Release, .Hard_Exit:
		if ok { return {}, fault("action carries an input it does not take") }
	case .Prepare, .Bind, .Identify, .Check, .Finish:
	}
	return Action{op = op, ok = ok, cap = slots}, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	phase := q.expect_string(q.field_value(row, "phase")) or_return
	ok: bool
	r.phase, ok = reflect.enum_from_name(flowapi.Phase, phase)
	if !ok { return r, fault("unknown phase") }
	r.cap = ranged(q.field_value(row, "cap"), 1, MAX_CAP, "capacity outside the model alphabet") or_return
	r.used = ranged(q.field_value(row, "used"), 0, MAX_USED, "attempt count outside the model alphabet") or_return
	r.service_owned = q.expect_bool(q.field_value(row, "serviceOwned")) or_return
	r.listener_owned = q.expect_bool(q.field_value(row, "listenerOwned")) or_return
	r.borrow = q.expect_bool(q.field_value(row, "borrow")) or_return
	r.authenticated = q.expect_bool(q.field_value(row, "authenticated")) or_return
	r.admitted = q.expect_bool(q.field_value(row, "admitted")) or_return
	r.stop = q.expect_bool(q.field_value(row, "stop")) or_return
	r.release_events = ranged(q.field_value(row, "releaseEvents"), 0, MAX_EVENTS, "event count outside the model alphabet") or_return
	r.dispatches = ranged(q.field_value(row, "dispatches"), 0, MAX_EVENTS, "dispatch count outside the model alphabet") or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	flowapi.session_init(&s.sess, u64(action.cap))
	s.accepted = true
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	sess := &s.sess
	switch action.op {
	case .Init:
		return false // init is only valid as the first state
	case .Prepare:   s.accepted = flowapi.session_prepare(sess, action.ok)
	case .Bind:      s.accepted = flowapi.session_bind(sess, action.ok)
	case .Begin:     s.accepted = flowapi.session_begin(sess)
	case .Identify:  s.accepted = flowapi.session_identify(sess, action.ok)
	case .Check:     s.accepted = flowapi.session_check(sess, action.ok)
	case .Dispatch:  s.accepted = flowapi.session_dispatch(sess)
	case .Finish:    s.accepted = flowapi.session_finish(sess, action.ok)
	case .Stop:      s.accepted = flowapi.session_stop(sess)
	case .Release:   s.accepted = flowapi.session_release(sess)
	case .Hard_Exit: s.accepted = flowapi.session_hard_exit(sess)
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	x := &s.sess
	ok := q.check_field(diffs, "accepted", expected.accepted, s.accepted)
	ok = q.check_field(diffs, "phase", expected.phase, x.phase) && ok
	ok = q.check_field(diffs, "cap", expected.cap, int(x.cap)) && ok
	ok = q.check_field(diffs, "used", expected.used, int(x.used)) && ok
	ok = q.check_field(diffs, "serviceOwned", expected.service_owned, x.service_owned) && ok
	ok = q.check_field(diffs, "listenerOwned", expected.listener_owned, x.listener_owned) && ok
	ok = q.check_field(diffs, "borrow", expected.borrow, x.borrow) && ok
	ok = q.check_field(diffs, "authenticated", expected.authenticated, x.authenticated) && ok
	ok = q.check_field(diffs, "admitted", expected.admitted, x.admitted) && ok
	ok = q.check_field(diffs, "stop", expected.stop, x.stop) && ok
	ok = q.check_field(diffs, "releaseEvents", expected.release_events, x.release_events) && ok
	ok = q.check_field(diffs, "dispatches", expected.dispatches, x.dispatches) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init:      return "init"
	case .Prepare:   return "prepare"
	case .Bind:      return "bind"
	case .Begin:     return "begin"
	case .Identify:  return "identify"
	case .Check:     return "check"
	case .Dispatch:  return "dispatch"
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
		name            = "flowapi",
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
