package main

// ITF replay runner for odin/workdetail/workdetail.qnt.
//
// Trace text is untrusted data. The operation name decodes to an enum, phase and
// read state names decode against fixed lists and every integer is range-checked
// against the model alphabet. An unknown name or an out-of-range value is a
// decode fault with a fixed message.
//
// Applying a step calls the production decisions of odin/workdetail (grant,
// guard_ok, slice_of) and the wrapper of odin/runtimesession (rs_*) with decoded
// inputs only, in the order of the host resolver: grant with the live session,
// then rs_dispatch, then the store read, then rs_settle. The store read is a
// stand-in that counts its own calls and returns the page decided by the
// production guard and slice. That count is the replay's own and is compared with
// the model. Actual observables come from production results. Expected fields
// are decoded on their own and compared at every step. They are never written
// into the state.
//
// The isolated mutant controls build this runner with -define:WD_MUTANT=NAME
// where NAME is profile, scope, guard, reread or end. Replaying its named
// witness through a mutant must diverge at the named step. The normal build
// has no mutant and compiles none of the alternatives.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import rs "../../runtimesession"
import wd ".."

STATE_VARS := [?]string {
	"op", "inShow", "inRoot", "inScope", "inOffset", "inLimit", "inGuard", "inGuardEq", "inTotal",
	"inOk", "accepted", "phase", "used", "serviceOwned", "listenerOwned", "borrow", "authenticated",
	"admitted", "stop", "releaseEvents", "dispatches", "readState",
	"granted", "served", "start", "shown", "total", "truncated", "version", "reads",
}

PHASES := [?]string{"New", "Prepared", "Ready", "Busy", "Draining", "Closed", "Dead"}

MAX_ROWS :: 1000000
MAX_LIMIT :: 100
MAX_USED :: 4
MAX_EVENTS :: 8
MUTANT :: #config(WD_MUTANT, "")
CURRENT :: u64(7) // the confirmed board version the guard is compared with

Op :: enum u8 {
	Init,
	Prepare,
	Bind,
	Begin,
	Identify,
	Check,
	Read,
	Settle,
	Finish,
	Stop,
	Release,
	Hard_Exit,
	Decide,
}

State :: struct {
	sess:           rs.Runtime_Session,
	accepted:       bool, // the result of the last production call
	granted:        bool,
	served:         bool,
	start:          int,
	shown:          int,
	total:          int,
	truncated:      bool,
	version:        int,
	reads:          int, // store read callbacks the replay itself made
	staged_ok:      bool, // the stand-in read succeeded
	staged_version: int,
}

Action :: struct {
	op:                     Op,
	ok:                     bool,
	show, root, scope:      bool,
	offset, limit:          int,
	has_guard, guard_equal: bool,
	total:                  int,
}

Expected :: struct {
	accepted:       bool,
	phase:          string,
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
	granted:        bool,
	served:         bool,
	start:          int,
	shown:          int,
	total:          int,
	truncated:      bool,
	version:        int,
	reads:          int,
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
	case "init":     return .Init, true
	case "prepare":  return .Prepare, true
	case "bind":     return .Bind, true
	case "begin":    return .Begin, true
	case "identify": return .Identify, true
	case "check":    return .Check, true
	case "read":     return .Read, true
	case "settle":   return .Settle, true
	case "finish":   return .Finish, true
	case "stop":     return .Stop, true
	case "release":  return .Release, true
	case "hardExit": return .Hard_Exit, true
	case "decide":   return .Decide, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	known: bool
	act.op, known = decode_op(name)
	if !known { return act, fault("unknown op") }
	act.ok = q.expect_bool(q.field_value(row, "inOk")) or_return
	switch act.op {
	case .Init, .Begin, .Read, .Stop, .Release, .Hard_Exit, .Decide:
		if act.ok { return act, fault("action carries an input it does not take") }
	case .Prepare, .Bind, .Identify, .Check, .Settle, .Finish:
	}
	act.show = q.expect_bool(q.field_value(row, "inShow")) or_return
	act.root = q.expect_bool(q.field_value(row, "inRoot")) or_return
	act.scope = q.expect_bool(q.field_value(row, "inScope")) or_return
	act.offset = ranged(q.field_value(row, "inOffset"), -1, MAX_ROWS, "offset outside the model alphabet") or_return
	act.limit = ranged(q.field_value(row, "inLimit"), 0, MAX_LIMIT, "limit outside the model alphabet") or_return
	act.has_guard = q.expect_bool(q.field_value(row, "inGuard")) or_return
	act.guard_equal = q.expect_bool(q.field_value(row, "inGuardEq")) or_return
	act.total = ranged(q.field_value(row, "inTotal"), 0, MAX_ROWS, "row count outside the model alphabet") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	phase := q.expect_string(q.field_value(row, "phase")) or_return
	known := false
	for name in PHASES {
		if name == phase { known = true }
	}
	if !known { return r, fault("unknown phase") }
	r.phase = phase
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
	ok: bool
	r.read, ok = reflect.enum_from_name(rs.Read_State, read)
	if !ok { return r, fault("unknown read state") }
	r.granted = q.expect_bool(q.field_value(row, "granted")) or_return
	r.served = q.expect_bool(q.field_value(row, "served")) or_return
	r.start = ranged(q.field_value(row, "start"), 0, MAX_ROWS, "start outside the model alphabet") or_return
	r.shown = ranged(q.field_value(row, "shown"), 0, MAX_ROWS, "shown count outside the model alphabet") or_return
	r.total = ranged(q.field_value(row, "total"), 0, MAX_ROWS, "row count outside the model alphabet") or_return
	r.truncated = q.expect_bool(q.field_value(row, "truncated")) or_return
	r.version = ranged(q.field_value(row, "version"), 0, MAX_EVENTS, "version outside the model alphabet") or_return
	r.reads = ranged(q.field_value(row, "reads"), 0, MAX_EVENTS, "read count outside the model alphabet") or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s^ = {}
	rs.rs_init(&s.sess)
	s.accepted = true
	return true
}

// Nothing granted and nothing exposed. The replay's own counts stay.
clear_out :: proc(s: ^State) {
	s.granted = false
	clear_page(s)
}

// The grant stays and nothing is exposed.
clear_page :: proc(s: ^State) {
	s.served = false
	s.start, s.shown, s.total, s.truncated, s.version = 0, 0, 0, false, 0
}

// The root field of the request: the profile root, or the other profile's.
request_field :: proc(action: Action) -> (wd.Profile, string) {
	p: wd.Profile = action.show ? .Show : .Lanes
	other: wd.Profile = action.show ? .Lanes : .Show
	return p, action.root ? wd.root_of(p) : wd.root_of(other)
}

// The confirmed version the request guard names, equal or not.
request_guard :: proc(action: Action) -> u64 {
	return action.guard_equal ? CURRENT : CURRENT + 1
}

// The production grant with the isolated mutants of the controls. The profile
// mutant grants the other profile's root and the scope mutant ignores the
// launch scope. The reread mutant hides the dispatch count from the grant.
grant_of :: proc(p: wd.Profile, scope, identity: bool, field: string, offset, limit: i64, has_guard, admitted, borrow: bool, dispatches: int) -> bool {
	profile := p
	scoped := scope
	count := dispatches
	when MUTANT == "profile" {
		profile = p == .Show ? .Lanes : .Show
	}
	when MUTANT == "scope" {
		scoped = true
	}
	when MUTANT == "reread" {
		count = 0
	}
	return wd.grant(profile, scoped, identity, true, field, offset, limit, has_guard, admitted, borrow, count)
}

// The production version guard. The guard mutant never refuses.
guard_of :: proc(has_guard: bool, guard: u64) -> bool {
	when MUTANT == "guard" {
		return true
	} else {
		return wd.guard_ok(has_guard, guard, CURRENT)
	}
}

// The production page. The end mutant marks an exact end truncated.
page_of :: proc(offset, limit: i64, total: int) -> wd.Page {
	pg := wd.slice_of(offset, limit, total)
	when MUTANT == "end" {
		if pg.shown > 0 && pg.start + pg.shown == pg.total { pg.truncated = true }
	}
	return pg
}

// The stand-in store read. It counts its own calls. It fails with a stale guard
// and otherwise returns the production page and the confirmed version.
stand_in_read :: proc(s: ^State, action: Action) {
	s.reads += 1
	s.staged_ok = guard_of(action.has_guard, request_guard(action))
	s.staged_version = int(CURRENT)
	clear_page(s)
	if s.staged_ok {
		pg := page_of(i64(action.offset), i64(action.limit), action.total)
		s.start, s.shown, s.total, s.truncated = pg.start, pg.shown, pg.total, pg.truncated
	}
}

// The grant of the pure decision, with no session in play.
decide_step :: proc(s: ^State, action: Action) {
	p, field := request_field(action)
	s.accepted = true
	clear_out(s)
	s.granted = grant_of(p, action.scope, true, field, i64(action.offset), i64(action.limit), action.has_guard, true, true, 0)
	s.served = s.granted && guard_of(action.has_guard, request_guard(action))
	if s.served {
		pg := page_of(i64(action.offset), i64(action.limit), action.total)
		s.start, s.shown, s.total, s.truncated = pg.start, pg.shown, pg.total, pg.truncated
		s.version = int(CURRENT)
	}
}

// The resolver entry in the order of the host. Grant with the live session, one
// dispatch, the store read. The page stays staged until settle.
read_step :: proc(s: ^State, action: Action) {
	p, field := request_field(action)
	b := &s.sess.base
	was_granted := s.sess.read == .Granted
	g := grant_of(p, action.scope, b.authenticated, field, i64(action.offset), i64(action.limit), action.has_guard, b.admitted, b.borrow, b.dispatches)
	s.accepted = g && rs.rs_dispatch(&s.sess)
	when MUTANT == "reread" {
		// A second read of a granted session is let through.
		if g && was_granted { s.accepted = true }
	}
	if s.accepted {
		clear_out(s)
		s.granted = true
		stand_in_read(s, action)
	} else if !was_granted {
		clear_out(s)
	}
}

settle_step :: proc(s: ^State, action: Action) {
	read_ok := action.ok && s.staged_ok
	s.accepted = rs.rs_settle(&s.sess, read_ok)
	if !s.accepted { return }
	if read_ok {
		s.served = true
		s.version = s.staged_version
	} else {
		clear_page(s)
	}
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	sess := &s.sess
	switch action.op {
	case .Init:
		return false // init is only valid as the first state
	case .Prepare:   s.accepted = rs.rs_prepare(sess, action.ok)
	case .Bind:      s.accepted = rs.rs_bind(sess, action.ok)
	case .Begin:
		s.accepted = rs.rs_begin(sess)
		if s.accepted { clear_out(s) }
	case .Identify:  s.accepted = rs.rs_identify(sess, action.ok)
	case .Check:     s.accepted = rs.rs_check(sess, action.ok)
	case .Read:      read_step(s, action)
	case .Settle:    settle_step(s, action)
	case .Finish:    s.accepted = rs.rs_finish(sess, action.ok)
	case .Stop:      s.accepted = rs.rs_stop(sess)
	case .Release:   s.accepted = rs.rs_release(sess)
	case .Hard_Exit:
		was_granted := sess.read == .Granted
		s.accepted = rs.rs_hard_exit(sess)
		if s.accepted && was_granted { clear_page(s) }
	case .Decide:
		if sess.read == .Granted {
			s.accepted = false
		} else {
			decide_step(s, action)
		}
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	x := &s.sess.base
	ok := q.check_field(diffs, "accepted", expected.accepted, s.accepted)
	ok = q.check_field(diffs, "phase", expected.phase, reflect.enum_string(x.phase)) && ok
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
	ok = q.check_field(diffs, "granted", expected.granted, s.granted) && ok
	ok = q.check_field(diffs, "served", expected.served, s.served) && ok
	ok = q.check_field(diffs, "start", expected.start, s.start) && ok
	ok = q.check_field(diffs, "shown", expected.shown, s.shown) && ok
	ok = q.check_field(diffs, "total", expected.total, s.total) && ok
	ok = q.check_field(diffs, "truncated", expected.truncated, s.truncated) && ok
	ok = q.check_field(diffs, "version", expected.version, s.version) && ok
	ok = q.check_field(diffs, "reads", expected.reads, s.reads) && ok
	// The production invariant holds after every step, whatever the model says.
	ok = q.check_field(diffs, "invariant", true, rs.rs_invariant(&s.sess)) && ok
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
	case .Read:      return "read"
	case .Settle:    return "settle"
	case .Finish:    return "finish"
	case .Stop:      return "stop"
	case .Release:   return "release"
	case .Hard_Exit: return "hardExit"
	case .Decide:    return "decide"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "workdetail",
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
