package main

// ITF replay runner for odin/servingadmission/servingadmission.qnt.
//
// It is a separate package that imports servingadmission by its public
// surface only. Trace text is untrusted data: every operation name, outcome and
// ACK state is decoded to an enum and every integer is range-checked against the
// model alphabet, so an unknown name or an out-of-range value is a decode fault
// with a fixed message and never reaches production code.
//
// Applying an action calls the public decisions with decoded inputs only.
// Actual state and effects come from the production State and the production
// Control_Effect. Expected fields are decoded on their own, compared, and never
// written into the state.
//
// A mutant build adds -define:SA_MUTANT=NAME and swaps one decision for a
// mutated one. Replaying the correct traces through it must diverge. The
// mutants are stale_ack, wrong_counts, late_expiry, unchecked_start,
// second_read, eof_survival and old_slot_release.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import sa ".."

STATE_VARS := [?]string {
	"op", "inG", "inR", "inK", "inSecs", "inHas", "inNow", "accepted", "outcome", "ackState",
	"ackRequest", "ackRunning", "ackQueued", "generation", "retired", "leaseLive", "leaseOwner",
	"leaseDeadline", "queued", "running", "ticket", "readGranted", "clock",
}

MUTANT :: #config(SA_MUTANT, "")

MAX_ID :: 8
MAX_SECS :: 100000
MAX_TICK :: 10_000_000_000_000

Op :: enum u8 {
	Init,
	Close,
	Confirm,
	Open,
	Retire,
	Queue,
	Start,
	Read,
	Finish,
	Eof,
}

Outcome_View :: enum u8 {
	None,
	Ack,
	Stale,
	Retired,
	Ignored,
}

Ack_View :: enum u8 {
	None,
	Closed,
	Expired,
	Open,
}

View :: struct {
	accepted:    bool,
	outcome:     Outcome_View,
	ack_state:   Ack_View,
	ack_request: int,
	ack_running: int,
	ack_queued:  int,
}

State :: struct {
	st:   sa.State,
	view: View,
}

Action :: struct {
	op:   Op,
	g, r, k, secs, now: int,
	has:  bool,
}

Expected :: struct {
	view:           View,
	generation:     int,
	retired:        bool,
	lease_live:     bool,
	lease_owner:    int,
	lease_deadline: int,
	queued:         int,
	running:        int,
	ticket:         int,
	read_granted:   bool,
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
	case "init":    return .Init, true
	case "close":   return .Close, true
	case "confirm": return .Confirm, true
	case "open":    return .Open, true
	case "retire":  return .Retire, true
	case "queue":   return .Queue, true
	case "start":   return .Start, true
	case "read":    return .Read, true
	case "finish":  return .Finish, true
	case "eof":     return .Eof, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil { return {}, e }
	name, e_op := q.expect_string(q.field_value(row, "op"))
	if e_op != nil { return {}, q.in_field(e_op, "op") }
	op, known := decode_op(name)
	if !known { return {}, fault("unknown op") }
	out = Action{op = op}
	out.g = ranged(q.field_value(row, "inG"), 0, MAX_ID, "generation outside the model alphabet") or_return
	out.r = ranged(q.field_value(row, "inR"), 0, MAX_ID, "request outside the model alphabet") or_return
	out.k = ranged(q.field_value(row, "inK"), 0, MAX_ID, "ticket outside the model alphabet") or_return
	out.secs = ranged(q.field_value(row, "inSecs"), -MAX_SECS, MAX_SECS, "seconds outside the model alphabet") or_return
	out.now = ranged(q.field_value(row, "inNow"), 0, MAX_TICK, "tick outside the model alphabet") or_return
	has, e_has := q.expect_bool(q.field_value(row, "inHas"))
	if e_has != nil { return {}, q.in_field(e_has, "inHas") }
	out.has = has
	// An action carries only the inputs it takes.
	takes_g := op != .Eof
	takes_r := op == .Close || op == .Confirm || op == .Open
	takes_k := op == .Queue || op == .Start || op == .Read || op == .Finish
	takes_secs := op == .Close
	takes_now := op != .Init
	if (!takes_g && out.g != 0) || (!takes_r && out.r != 0) || (!takes_k && out.k != 0) ||
	   (!takes_secs && (out.secs != 0 || out.has)) || (!takes_now && out.now != 0) {
		return {}, fault("action carries an input it does not take")
	}
	return out, nil
}

decode_view :: proc(row: q.Record) -> (v: View, err: q.Decode_Error) {
	v.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	outcome := q.expect_string(q.field_value(row, "outcome")) or_return
	switch outcome {
	case "none":    v.outcome = .None
	case "ack":     v.outcome = .Ack
	case "stale":   v.outcome = .Stale
	case "retired": v.outcome = .Retired
	case "ignored": v.outcome = .Ignored
	case:           return v, fault("unknown outcome")
	}
	ack := q.expect_string(q.field_value(row, "ackState")) or_return
	switch ack {
	case "none":    v.ack_state = .None
	case "CLOSED":  v.ack_state = .Closed
	case "EXPIRED": v.ack_state = .Expired
	case "OPEN":    v.ack_state = .Open
	case:           return v, fault("unknown ACK state")
	}
	v.ack_request = ranged(q.field_value(row, "ackRequest"), 0, MAX_ID, "ACK request outside the model alphabet") or_return
	v.ack_running = ranged(q.field_value(row, "ackRunning"), 0, 1, "ACK count outside the model alphabet") or_return
	v.ack_queued = ranged(q.field_value(row, "ackQueued"), 0, 1, "ACK count outside the model alphabet") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.view = decode_view(row) or_return
	r.generation = ranged(q.field_value(row, "generation"), 1, MAX_ID, "generation outside the model alphabet") or_return
	r.retired = q.expect_bool(q.field_value(row, "retired")) or_return
	r.lease_live = q.expect_bool(q.field_value(row, "leaseLive")) or_return
	r.lease_owner = ranged(q.field_value(row, "leaseOwner"), 0, MAX_ID, "lease owner outside the model alphabet") or_return
	r.lease_deadline = ranged(q.field_value(row, "leaseDeadline"), 0, MAX_TICK + 600 * 1_000_000_000, "deadline outside the model alphabet") or_return
	r.queued = ranged(q.field_value(row, "queued"), 0, 1, "count outside the model alphabet") or_return
	r.running = ranged(q.field_value(row, "running"), 0, 1, "count outside the model alphabet") or_return
	r.ticket = ranged(q.field_value(row, "ticket"), 0, MAX_ID, "ticket outside the model alphabet") or_return
	r.read_granted = q.expect_bool(q.field_value(row, "readGranted")) or_return
	return
}

plain_view :: proc(accepted: bool) -> View {
	return View{accepted = accepted}
}

control_view :: proc(e: sa.Control_Effect) -> View {
	switch e.outcome {
	case .Ack:
		state := Ack_View.Closed
		switch e.state {
		case .Closed:  state = .Closed
		case .Expired: state = .Expired
		case .Open:    state = .Open
		}
		return View{accepted = true, outcome = .Ack, ack_state = state, ack_request = int(e.request),
			ack_running = int(e.running), ack_queued = int(e.queued)}
	case .Stale:   return View{outcome = .Stale}
	case .Retired: return View{accepted = true, outcome = .Retired}
	case .Ignored: return View{outcome = .Ignored}
	}
	return View{}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	state, ok := sa.init(u64(action.g))
	if !ok { return false }
	s.st = state
	s.view = plain_view(true)
	return true
}

control_step :: proc(s: ^State, kind: sa.Control_Kind, a: Action) {
	now := u64(a.now)
	when MUTANT == "late_expiry" {
		if now > 0 { now -= 1 }
	}
	c := sa.Control{kind = kind, generation = u64(a.g), request = u64(a.r), seconds = i64(a.secs), has_seconds = a.has}
	effect := sa.control(&s.st, c, now)
	s.view = control_view(effect)
	when MUTANT == "stale_ack" {
		if effect.outcome == .Stale {
			s.view = View{accepted = true, outcome = .Ack, ack_state = .Closed, ack_request = a.r,
				ack_running = int(s.st.running), ack_queued = int(s.st.queued)}
		}
	}
	when MUTANT == "wrong_counts" {
		if s.view.outcome == .Ack { s.view.ack_queued = 0 }
	}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	g, k, now := u64(a.g), u64(a.k), u64(a.now)
	when MUTANT == "late_expiry" {
		if now > 0 { now -= 1 } // queue and start read the clock one tick early
	}
	ok := false
	switch a.op {
	case .Init:
		return false // init is only valid as the first state
	case .Close:   control_step(s, .Close, a)
	case .Confirm: control_step(s, .Confirm, a)
	case .Open:    control_step(s, .Open, a)
	case .Retire:  control_step(s, .Retire, a)
	case .Queue:
		ok = sa.queue(&s.st, g, k, now)
		s.view = plain_view(ok)
	case .Start:
		when MUTANT == "unchecked_start" {
			saved := s.st
			s.st.lease_live = false
			ok = sa.start(&s.st, g, k, now)
			if ok {
				s.st.lease_live, s.st.lease_owner, s.st.lease_deadline = saved.lease_live, saved.lease_owner, saved.lease_deadline
			}
		} else {
			ok = sa.start(&s.st, g, k, now)
		}
		s.view = plain_view(ok)
	case .Read:
		when MUTANT == "second_read" {
			s.st.read_granted = false
		}
		ok = sa.read(&s.st, g, k)
		s.view = plain_view(ok)
	case .Finish:
		when MUTANT == "old_slot_release" {
			k = s.st.ticket
		}
		ok = sa.finish(&s.st, g, k)
		s.view = plain_view(ok)
	case .Eof:
		when MUTANT != "eof_survival" {
			sa.retire(&s.st)
		}
		s.view = plain_view(true)
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	x := &s.st
	ok := q.check_field(diffs, "accepted", e.view.accepted, s.view.accepted)
	ok = q.check_field(diffs, "outcome", e.view.outcome, s.view.outcome) && ok
	ok = q.check_field(diffs, "ackState", e.view.ack_state, s.view.ack_state) && ok
	ok = q.check_field(diffs, "ackRequest", e.view.ack_request, s.view.ack_request) && ok
	ok = q.check_field(diffs, "ackRunning", e.view.ack_running, s.view.ack_running) && ok
	ok = q.check_field(diffs, "ackQueued", e.view.ack_queued, s.view.ack_queued) && ok
	ok = q.check_field(diffs, "generation", e.generation, int(x.generation)) && ok
	ok = q.check_field(diffs, "retired", e.retired, x.retired) && ok
	ok = q.check_field(diffs, "leaseLive", e.lease_live, x.lease_live) && ok
	ok = q.check_field(diffs, "leaseOwner", e.lease_owner, int(x.lease_owner)) && ok
	ok = q.check_field(diffs, "leaseDeadline", e.lease_deadline, int(x.lease_deadline)) && ok
	ok = q.check_field(diffs, "queued", e.queued, int(x.queued)) && ok
	ok = q.check_field(diffs, "running", e.running, int(x.running)) && ok
	ok = q.check_field(diffs, "ticket", e.ticket, int(x.ticket)) && ok
	ok = q.check_field(diffs, "readGranted", e.read_granted, x.read_granted) && ok
	// The production invariant holds in every replayed state.
	if !sa.invariant(x) {
		ok = q.check_field(diffs, "invariant", true, false) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:    return "init"
	case .Close:   return "close"
	case .Confirm: return "confirm"
	case .Open:    return "open"
	case .Retire:  return "retire"
	case .Queue:   return "queue"
	case .Start:   return "start"
	case .Read:    return "read"
	case .Finish:  return "finish"
	case .Eof:     return "eof"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "servingadmission",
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
