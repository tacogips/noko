package main

// ITF replay runner for odin/loopviews/loopviews.qnt.
//
// Trace text is untrusted data. Every operation name and phase decodes to an
// enum and every integer is range-checked against the model alphabet. Applying
// an action calls the production loopviews decisions and the production rs_*
// transitions with decoded inputs only. Expected fields are decoded on their
// own, compared and never written into the state.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import flowapi "../../flowapi"
import rs "../../runtimesession"
import lv ".."

STATE_VARS := [?]string {
	"op", "inOk", "inClose", "inQuery", "inId", "inRev", "accepted", "phase", "used", "serviceOwned", "listenerOwned",
	"borrow", "authenticated", "admitted", "stop", "releaseEvents", "dispatches", "readState", "allowed", "opened",
	"dem1", "dem2", "conf1", "conf2", "loads", "poisoned", "fenced", "settled", "published",
}

MAX_COUNT :: 64

Op :: enum u8 {
	Init, Prepare, Bind, Begin, Identify, Authorize, Admit, Dispatch, Demand, Replay, Loss, Complete, Publish, Finish,
	Stop, Release, Hard_Exit,
}

OP_NAMES := [Op]string {
	.Init = "init", .Prepare = "prepare", .Bind = "bind", .Begin = "begin", .Identify = "identify",
	.Authorize = "authorize", .Admit = "admit", .Dispatch = "dispatch", .Demand = "demand", .Replay = "replay",
	.Loss = "loss", .Complete = "complete", .Publish = "publish", .Finish = "finish", .Stop = "stop",
	.Release = "release", .Hard_Exit = "hardExit",
}

State :: struct {
	sess:     rs.Runtime_Session,
	batch:    lv.Batch,
	accepted: bool,
	allowed:  bool,
	loads:    int,
}

Action :: struct {
	op:    Op,
	ok:    bool,
	close: bool,
	query: bool,
	id:    int,
	rev:   int,
}

Expected :: struct {
	accepted, service_owned, listener_owned, borrow, authenticated, admitted, stop: bool,
	allowed, opened, dem1, dem2, conf1, conf2, poisoned, fenced, settled, published: bool,
	phase: flowapi.Phase,
	read: rs.Read_State,
	used, release_events, dispatches, loads: int,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault(detail) }
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	name := q.expect_string(q.field_value(row, "op")) or_return
	known := false
	for text, op in OP_NAMES {
		if text == name { r.op, known = op, true }
	}
	if !known { return r, fault("unknown op") }
	r.ok = q.expect_bool(q.field_value(row, "inOk")) or_return
	r.close = q.expect_bool(q.field_value(row, "inClose")) or_return
	r.query = q.expect_bool(q.field_value(row, "inQuery")) or_return
	r.id = ranged(q.field_value(row, "inId"), 0, 3, "id outside the model alphabet") or_return
	r.rev = ranged(q.field_value(row, "inRev"), 0, 7, "revision outside the model alphabet") or_return
	return r, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	flag :: proc(row: q.Record, name: string) -> (bool, q.Decode_Error) {
		return q.expect_bool(q.field_value(row, name))
	}
	r.accepted = flag(row, "accepted") or_return
	r.service_owned = flag(row, "serviceOwned") or_return
	r.listener_owned = flag(row, "listenerOwned") or_return
	r.borrow = flag(row, "borrow") or_return
	r.authenticated = flag(row, "authenticated") or_return
	r.admitted = flag(row, "admitted") or_return
	r.stop = flag(row, "stop") or_return
	r.allowed = flag(row, "allowed") or_return
	r.opened = flag(row, "opened") or_return
	r.dem1 = flag(row, "dem1") or_return
	r.dem2 = flag(row, "dem2") or_return
	r.conf1 = flag(row, "conf1") or_return
	r.conf2 = flag(row, "conf2") or_return
	r.poisoned = flag(row, "poisoned") or_return
	r.fenced = flag(row, "fenced") or_return
	r.settled = flag(row, "settled") or_return
	r.published = flag(row, "published") or_return
	phase := q.expect_string(q.field_value(row, "phase")) or_return
	ok: bool
	r.phase, ok = reflect.enum_from_name(flowapi.Phase, phase)
	if !ok { return r, fault("unknown phase") }
	read := q.expect_string(q.field_value(row, "readState")) or_return
	r.read, ok = reflect.enum_from_name(rs.Read_State, read)
	if !ok { return r, fault("unknown read state") }
	r.used = ranged(q.field_value(row, "used"), 0, MAX_COUNT, "attempt count outside the model alphabet") or_return
	r.release_events = ranged(q.field_value(row, "releaseEvents"), 0, MAX_COUNT, "event count outside the model alphabet") or_return
	r.dispatches = ranged(q.field_value(row, "dispatches"), 0, MAX_COUNT, "dispatch count outside the model alphabet") or_return
	r.loads = ranged(q.field_value(row, "loads"), 0, MAX_COUNT, "load count outside the model alphabet") or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s^ = {}
	rs.rs_init(&s.sess)
	s.accepted = true
	return lv.batch_init(&s.batch, []u64{1, 2}, []u64{5, 7})
}

// A resolver only runs inside the granted read with a live borrow.
granted_read :: proc(s: ^State) -> bool {
	return s.sess.read == .Granted && s.sess.base.borrow
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	sess := &s.sess
	b := &s.batch
	switch action.op {
	case .Init:     return false
	case .Prepare:  s.accepted = rs.rs_prepare(sess, action.ok)
	case .Bind:     s.accepted = rs.rs_bind(sess, action.ok)
	case .Begin:    s.accepted = rs.rs_begin(sess)
	case .Identify: s.accepted = rs.rs_identify(sess, action.ok)
	case .Authorize:
		_, member := lv.batch_slot(b, u64(action.id))
		s.allowed = action.ok && action.query && member
		s.accepted = s.allowed
	case .Admit:
		s.accepted = s.allowed && rs.rs_check(sess, true)
	case .Dispatch:
		s.accepted = false
		if rs.rs_dispatch(sess) {
			s.accepted = action.ok && lv.batch_open(b)
			if !s.accepted {
				_ = rs.rs_settle(sess, false)
				lv.batch_poison(b)
			}
		}
	case .Demand:
		s.accepted = false
		if granted_read(s) {
			_, load, ok := lv.batch_demand(b, u64(action.id))
			if ok && load { s.loads += 1 }
			s.accepted = ok
		}
	case .Replay:
		s.accepted = false
		slot, member := lv.batch_slot(b, u64(action.id))
		if granted_read(s) && member { s.accepted = lv.batch_confirm(b, slot, u64(action.rev)) }
	case .Loss:
		s.accepted = sess.read == .Granted
		if s.accepted { lv.batch_poison(b) }
	case .Complete:
		s.accepted = false
		if granted_read(s) {
			fenced := lv.batch_fence(b, action.ok)
			settled := rs.rs_settle(sess, fenced && action.close)
			s.accepted = lv.batch_settle(b, settled && fenced && action.close)
		}
	case .Publish:   s.accepted = sess.base.borrow && lv.batch_publish(b)
	case .Finish:    s.accepted = rs.rs_finish(sess, action.ok)
	case .Stop:      s.accepted = rs.rs_stop(sess)
	case .Release:   s.accepted = rs.rs_release(sess)
	case .Hard_Exit: s.accepted = rs.rs_hard_exit(sess)
	}
	return true
}

compare :: proc(s: ^State, x: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	base := &s.sess.base
	b := &s.batch
	ok := q.check_field(diffs, "accepted", x.accepted, s.accepted)
	ok = q.check_field(diffs, "phase", x.phase, base.phase) && ok
	ok = q.check_field(diffs, "used", x.used, int(base.used)) && ok
	ok = q.check_field(diffs, "serviceOwned", x.service_owned, base.service_owned) && ok
	ok = q.check_field(diffs, "listenerOwned", x.listener_owned, base.listener_owned) && ok
	ok = q.check_field(diffs, "borrow", x.borrow, base.borrow) && ok
	ok = q.check_field(diffs, "authenticated", x.authenticated, base.authenticated) && ok
	ok = q.check_field(diffs, "admitted", x.admitted, base.admitted) && ok
	ok = q.check_field(diffs, "stop", x.stop, base.stop) && ok
	ok = q.check_field(diffs, "releaseEvents", x.release_events, base.release_events) && ok
	ok = q.check_field(diffs, "dispatches", x.dispatches, base.dispatches) && ok
	ok = q.check_field(diffs, "readState", x.read, s.sess.read) && ok
	ok = q.check_field(diffs, "allowed", x.allowed, s.allowed) && ok
	ok = q.check_field(diffs, "opened", x.opened, b.opened) && ok
	ok = q.check_field(diffs, "dem1", x.dem1, b.demanded & 1 != 0) && ok
	ok = q.check_field(diffs, "dem2", x.dem2, b.demanded & 2 != 0) && ok
	ok = q.check_field(diffs, "conf1", x.conf1, b.confirmed & 1 != 0) && ok
	ok = q.check_field(diffs, "conf2", x.conf2, b.confirmed & 2 != 0) && ok
	ok = q.check_field(diffs, "loads", x.loads, s.loads) && ok
	ok = q.check_field(diffs, "poisoned", x.poisoned, b.poisoned) && ok
	ok = q.check_field(diffs, "fenced", x.fenced, b.fenced) && ok
	ok = q.check_field(diffs, "settled", x.settled, b.settled) && ok
	ok = q.check_field(diffs, "published", x.published, b.published) && ok
	return ok
}

action_name :: proc(action: Action) -> string { return OP_NAMES[action.op] }

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "loopviews",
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
