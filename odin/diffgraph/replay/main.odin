package main

// ITF replay runner for odin/diffgraph/diffgraph.qnt.
//
// Trace text is untrusted data. Every operation name and phase decodes to an
// enum and every integer is range-checked against the model alphabet. An
// unknown name or an out-of-range value is a decode fault with a fixed message.
//
// Applying an action calls the production predicates of odin/diffgraph and the
// production wrapper procedures rs_* with decoded inputs only. Actual
// observables come from the production state. Expected fields are decoded on
// their own, compared and never written into the state. The compared
// observables are acceptance, phase, borrow, read count, the ordered bound IDs,
// the settlement outcome and the publication.
//
// The isolated mutant controls build this runner with -define:DG_MUTANT=NAME
// where NAME is identity, spent, ordered or confirm. Replaying the named
// witness through a mutant must diverge at the named step.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import flowapi "../../flowapi"
import rs "../../runtimesession"
import dg ".."

STATE_VARS := [?]string {
	"op", "inOk", "inQuery", "inRoot", "inComplete", "inOwnL", "inOwnR", "inRevL", "inRevR", "boundL", "boundR",
	"accepted", "phase", "used", "serviceOwned", "listenerOwned", "borrow", "authenticated", "admitted", "stop",
	"releaseEvents", "dispatches", "readState", "reads", "confirmed", "projected", "published",
}

MAX_USED :: 4
MAX_EVENTS :: 8
MAX_ID :: 1000
MUTANT :: #config(DG_MUTANT, "")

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
	Publish,
	Finish,
	Stop,
	Release,
	Hard_Exit,
}

State :: struct {
	sess:      rs.Runtime_Session,
	accepted:  bool,
	bound_l:   int,
	bound_r:   int,
	reads:     int,
	confirmed: bool,
	projected: bool,
	published: bool,
}

Action :: struct {
	op:       Op,
	ok:       bool,
	query:    bool,
	root:     bool,
	complete: bool,
	own_l:    int,
	own_r:    int,
	rev_l:    int,
	rev_r:    int,
	bound_l:  int,
	bound_r:  int,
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
	confirmed:      bool,
	projected:      bool,
	published:      bool,
	bound_l:        int,
	bound_r:        int,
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
	case "publish":   return .Publish, true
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
	in_q, e_q := q.expect_bool(q.field_value(row, "inQuery"))
	if e_q != nil { return {}, q.in_field(e_q, "inQuery") }
	in_r, e_r := q.expect_bool(q.field_value(row, "inRoot"))
	if e_r != nil { return {}, q.in_field(e_r, "inRoot") }
	comp, e_c := q.expect_bool(q.field_value(row, "inComplete"))
	if e_c != nil { return {}, q.in_field(e_c, "inComplete") }
	ol, e_ol := ranged(q.field_value(row, "inOwnL"), 0, MAX_ID, "id outside the model alphabet")
	if e_ol != nil { return {}, q.in_field(e_ol, "inOwnL") }
	orr, e_or := ranged(q.field_value(row, "inOwnR"), 0, MAX_ID, "id outside the model alphabet")
	if e_or != nil { return {}, q.in_field(e_or, "inOwnR") }
	rl, e_rl := ranged(q.field_value(row, "inRevL"), 0, MAX_ID, "revision outside the model alphabet")
	if e_rl != nil { return {}, q.in_field(e_rl, "inRevL") }
	rr, e_rr := ranged(q.field_value(row, "inRevR"), 0, MAX_ID, "revision outside the model alphabet")
	if e_rr != nil { return {}, q.in_field(e_rr, "inRevR") }
	bl, e_bl := ranged(q.field_value(row, "boundL"), 1, MAX_ID, "bound id outside the model alphabet")
	if e_bl != nil { return {}, q.in_field(e_bl, "boundL") }
	br, e_br := ranged(q.field_value(row, "boundR"), 1, MAX_ID, "bound id outside the model alphabet")
	if e_br != nil { return {}, q.in_field(e_br, "boundR") }
	// An action carries only the inputs it takes.
	takes_ok := op == .Prepare || op == .Bind || op == .Identify || op == .Finish || op == .Dispatch || op == .Authorize || op == .Read
	if ok && !takes_ok { return {}, fault("action carries an input it does not take") }
	if (in_q || in_r) && op != .Authorize { return {}, fault("action carries an input it does not take") }
	if (comp || ol != 0 || orr != 0 || rl != 0 || rr != 0) && op != .Read { return {}, fault("action carries an input it does not take") }
	return Action{op = op, ok = ok, query = in_q, root = in_r, complete = comp, own_l = ol, own_r = orr, rev_l = rl, rev_r = rr, bound_l = bl, bound_r = br}, nil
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
	r.confirmed = q.expect_bool(q.field_value(row, "confirmed")) or_return
	r.projected = q.expect_bool(q.field_value(row, "projected")) or_return
	r.published = q.expect_bool(q.field_value(row, "published")) or_return
	r.bound_l = ranged(q.field_value(row, "boundL"), 1, MAX_ID, "bound id outside the model alphabet") or_return
	r.bound_r = ranged(q.field_value(row, "boundR"), 1, MAX_ID, "bound id outside the model alphabet") or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s^ = {}
	rs.rs_init(&s.sess)
	s.accepted = true
	s.bound_l, s.bound_r = action.bound_l, action.bound_r
	return true
}

// The production admission predicate, with the isolated identity mutant.
admit :: proc(p, query, root: bool) -> bool {
	when MUTANT == "identity" {
		return dg.admit(true, query, root)
	} else {
		return dg.admit(p, query, root)
	}
}

// The production read grant. The model's scope input is the launch scope, and
// identity and query root hold for any request that was admitted.
dispatch :: proc(sess: ^rs.Runtime_Session, scope: bool) -> bool {
	b := &sess.base
	if !dg.grant(scope, b.authenticated, b.admitted, b.admitted, b.borrow, b.dispatches) { return false }
	return rs.rs_dispatch(sess)
}

// The production confirmation decision on decoded inputs, with the isolated
// ordered and confirm mutants applied to its inputs.
confirm :: proc(s: ^State, a: Action) -> bool {
	bl, br := u64(s.bound_l), u64(s.bound_r)
	ol, or_, rl, rr := u64(a.own_l), u64(a.own_r), u64(a.rev_l), u64(a.rev_r)
	when MUTANT == "confirm" {
		return dg.confirmed(true, bl, br, ol, or_, rl, rr)
	} else when MUTANT == "ordered" {
		return dg.confirmed(a.ok, bl, br, ol, or_, rl, rr) || dg.confirmed(a.ok, bl, br, or_, ol, rl, rr)
	} else {
		return dg.confirmed(a.ok, bl, br, ol, or_, rl, rr)
	}
}

// The resolver's single confirmed read after a granted dispatch.
read :: proc(s: ^State, a: Action) -> bool {
	when MUTANT == "spent" {
		if s.sess.read != .Granted || !s.sess.base.borrow { return false }
	} else {
		if s.sess.read != .Granted || !s.sess.base.borrow || s.reads != 0 { return false }
	}
	s.reads += 1
	s.confirmed = confirm(s, a)
	s.projected = a.complete
	return true
}

// The resolver's publication decision after the settlement.
publish :: proc(s: ^State) -> bool {
	settled := s.sess.read == .Succeeded && s.sess.base.borrow
	if !dg.publish(settled, s.confirmed, s.projected, s.reads, s.published) { return false }
	s.published = true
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
	case .Authorize: s.accepted = rs.rs_check(sess, admit(action.ok, action.query, action.root))
	case .Dispatch:  s.accepted = dispatch(sess, action.ok)
	case .Read:      s.accepted = read(s, action)
	case .Settle:    s.accepted = rs.rs_settle(sess, dg.settles(s.confirmed, s.projected))
	case .Publish:   s.accepted = publish(s)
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
	ok = q.check_field(diffs, "confirmed", expected.confirmed, s.confirmed) && ok
	ok = q.check_field(diffs, "projected", expected.projected, s.projected) && ok
	ok = q.check_field(diffs, "published", expected.published, s.published) && ok
	ok = q.check_field(diffs, "boundL", expected.bound_l, s.bound_l) && ok
	ok = q.check_field(diffs, "boundR", expected.bound_r, s.bound_r) && ok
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
	case .Publish:   return "publish"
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
		name            = "diffgraph",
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
