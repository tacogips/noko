package main

// ITF replay runner for odin/controlsession/rerun.qnt.
//
// Trace text is untrusted data. Every action name and tuple kind is decoded to
// an enum and every integer is range-checked against the model alphabet, so a
// marker string never reaches a diagnostic or production code. Applying an
// action calls only the production cs_* and cs_rerun_* procedures with decoded
// inputs. Observables come from the production Control value. Expected fields
// are decoded on their own, compared, and never written into the state.
//
// The targeted controls build this runner with -define:RR_MUTANT=NAME. The
// mutants are in mutant.odin and change one decision each. Replaying a correct
// trace through one must diverge with a state mismatch.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import cs ".."

STATE_VARS := [?]string {
	"op", "inGen", "inRq", "inOb", "inSrc", "inFree", "inLive", "inOk", "accepted", "reserved", "dispatches",
	"admissions", "settlements", "replies", "closed", "retired",
}

MUTANT :: #config(RR_MUTANT, "")

// The model constants of rerun.qnt.
MODEL_GENERATION :: 7

Op :: enum u8 {
	Init,
	Reserve,
	Dispatch,
	Admit,
	Settle,
	Reply,
	Retire,
}

// Which single field of a tuple deviates from the authorized one.
Kind :: enum u8 {
	Ok,
	Parent,
	Child,
	Rev,
	Step,
	Grant,
}

State :: struct {
	c:        cs.Control,
	accepted: bool,
}

Action :: struct {
	op:   Op,
	gen:  u64,
	rq:   Kind,
	ob:   Kind,
	src:  bool,
	free: bool,
	live: bool,
	ok:   bool,
}

Expected :: struct {
	accepted:    bool,
	reserved:    u8,
	dispatches:  u8,
	admissions:  u8,
	settlements: u8,
	replies:     u8,
	closed:      bool,
	retired:     bool,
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
	case "reserve":  return .Reserve, true
	case "dispatch": return .Dispatch, true
	case "admit":    return .Admit, true
	case "settle":   return .Settle, true
	case "reply":    return .Reply, true
	case "retire":   return .Retire, true
	}
	return .Init, false
}

decode_kind :: proc(name: string) -> (Kind, bool) {
	switch name {
	case "ok":     return .Ok, true
	case "parent": return .Parent, true
	case "child":  return .Child, true
	case "rev":    return .Rev, true
	case "step":   return .Step, true
	case "grant":  return .Grant, true
	}
	return .Ok, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil { return {}, e }
	name, e_op := q.expect_string(q.field_value(row, "op"))
	if e_op != nil { return {}, q.in_field(e_op, "op") }
	op, known := decode_op(name)
	if !known { return {}, fault("unknown op") }
	gen, e_gen := ranged(q.field_value(row, "inGen"), 0, 8, "generation outside the model alphabet")
	if e_gen != nil { return {}, q.in_field(e_gen, "inGen") }
	rq_name, e_rq := q.expect_string(q.field_value(row, "inRq"))
	if e_rq != nil { return {}, q.in_field(e_rq, "inRq") }
	rq, rq_known := decode_kind(rq_name)
	if !rq_known { return {}, fault("unknown tuple kind") }
	ob_name, e_ob := q.expect_string(q.field_value(row, "inOb"))
	if e_ob != nil { return {}, q.in_field(e_ob, "inOb") }
	ob, ob_known := decode_kind(ob_name)
	if !ob_known { return {}, fault("unknown tuple kind") }
	src, e_src := q.expect_bool(q.field_value(row, "inSrc"))
	if e_src != nil { return {}, q.in_field(e_src, "inSrc") }
	free, e_free := q.expect_bool(q.field_value(row, "inFree"))
	if e_free != nil { return {}, q.in_field(e_free, "inFree") }
	live, e_live := q.expect_bool(q.field_value(row, "inLive"))
	if e_live != nil { return {}, q.in_field(e_live, "inLive") }
	ok, e_ok := q.expect_bool(q.field_value(row, "inOk"))
	if e_ok != nil { return {}, q.in_field(e_ok, "inOk") }
	switch op {
	case .Init, .Retire, .Reserve, .Dispatch, .Reply:
		if rq != .Ok || ob != .Ok || src || free || live || ok { return {}, fault("action carries an input it does not take") }
		if (op == .Init || op == .Retire) && gen != 0 { return {}, fault("action carries an input it does not take") }
	case .Settle:
		if rq != .Ok || ob != .Ok || src || free || live { return {}, fault("action carries an input it does not take") }
	case .Admit:
		if ok { return {}, fault("action carries an input it does not take") }
	}
	return Action{op = op, gen = u64(gen), rq = rq, ob = ob, src = src, free = free, live = live, ok = ok}, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	r.reserved = u8(ranged(q.field_value(row, "reserved"), 0, 8, "count outside the model alphabet") or_return)
	r.dispatches = u8(ranged(q.field_value(row, "dispatches"), 0, 8, "count outside the model alphabet") or_return)
	r.admissions = u8(ranged(q.field_value(row, "admissions"), 0, 8, "count outside the model alphabet") or_return)
	r.settlements = u8(ranged(q.field_value(row, "settlements"), 0, 8, "count outside the model alphabet") or_return)
	r.replies = u8(ranged(q.field_value(row, "replies"), 0, 8, "count outside the model alphabet") or_return)
	r.closed = q.expect_bool(q.field_value(row, "closed")) or_return
	r.retired = q.expect_bool(q.field_value(row, "retired")) or_return
	return
}

// The authorized tuple of the model.
authorized :: proc() -> cs.Rerun_Tuple {
	t := cs.Rerun_Tuple{parent = 7, child = 8, revision = 12, step = "review"}
	t.grant[0], t.grant[31] = 0xaa, 0x55
	return t
}

// The tuple with at most one deviating field.
tuple_of :: proc(kind: Kind) -> cs.Rerun_Tuple {
	t := authorized()
	switch kind {
	case .Ok:
	case .Parent: t.parent = 9
	case .Child:  t.child = 9
	case .Rev:    t.revision = 11
	case .Step:   t.step = "other"
	case .Grant:  t.grant[5] = 1
	}
	return t
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s.accepted = cs.cs_rerun_init(&s.c, MODEL_GENERATION, authorized())
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	c := &s.c
	switch action.op {
	case .Init:     return false // init is only valid as the first state
	case .Reserve:  s.accepted = cs.cs_reserve(c, action.gen)
	case .Dispatch: s.accepted = cs.cs_dispatch(c, action.gen)
	case .Admit:
		facts := cs.Rerun_Facts{source_verified = action.src, child_free = action.free, authority_live = action.live}
		s.accepted = admit(c, action.gen, tuple_of(action.rq), authorized(), tuple_of(action.ob), facts)
	case .Settle:   s.accepted = cs.cs_rerun_settle(c, action.gen, action.ok, action.ok)
	case .Reply:    s.accepted = reply(c, action.gen)
	case .Retire:   s.accepted = cs.cs_retire(c)
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	c := &s.c
	ok := q.check_field(diffs, "accepted", expected.accepted, s.accepted)
	ok = q.check_field(diffs, "reserved", expected.reserved, c.reserved) && ok
	ok = q.check_field(diffs, "dispatches", expected.dispatches, c.dispatches) && ok
	ok = q.check_field(diffs, "admissions", expected.admissions, c.admissions) && ok
	ok = q.check_field(diffs, "settlements", expected.settlements, c.settlements) && ok
	ok = q.check_field(diffs, "replies", expected.replies, c.replies) && ok
	ok = q.check_field(diffs, "closed", expected.closed, c.closed) && ok
	ok = q.check_field(diffs, "retired", expected.retired, c.retired) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init:     return "init"
	case .Reserve:  return "reserve"
	case .Dispatch: return "dispatch"
	case .Admit:    return "admit"
	case .Settle:   return "settle"
	case .Reply:    return "reply"
	case .Retire:   return "retire"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "rerun",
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
