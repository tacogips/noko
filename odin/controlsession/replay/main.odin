package main

// ITF replay runner for odin/controlsession/controlsession.qnt.
//
// Trace text is untrusted data. Every operation name and operation scope is
// decoded to an enum and every integer is range-checked against the model
// alphabet, so a marker string never reaches a diagnostic or production code.
// Applying an action calls only the production cs_* procedures with decoded
// inputs. Observables come from the production Control value. Expected fields
// are decoded on their own, compared, and never written into the state.
//
// The targeted controls build this runner with -define:CS_MUTANT=NAME. The
// mutants are in mutant.odin and change one decision each: revision, retire,
// dispatch and rearm. Replaying a correct trace through one must diverge.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import cs ".."

STATE_VARS := [?]string {
	"op", "inGen", "inOp", "inRev", "inOk", "accepted", "reserved", "dispatches",
	"admissions", "settlements", "replies", "closed", "retired",
}

MUTANT :: #config(CS_MUTANT, "")

// The model constants of controlsession.qnt.
MODEL_GENERATION :: 7
MODEL_REVISION :: 12
MODEL_OP :: cs.Operation.Resume

Op :: enum u8 {
	Init,
	Reserve,
	Dispatch,
	Admit,
	Settle,
	Reply,
	Retire,
}

State :: struct {
	c:        cs.Control,
	accepted: bool,
}

Action :: struct {
	op:   Op,
	gen:  u64,
	scope: cs.Operation,
	rev:  u64,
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

decode_scope :: proc(name: string) -> (cs.Operation, bool) {
	switch name {
	case "None":     return .None, true
	case "Cancel":   return .Cancel, true
	case "Resume":   return .Resume, true
	case "Continue": return .Continue, true
	}
	return .None, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil { return {}, e }
	name, e_op := q.expect_string(q.field_value(row, "op"))
	if e_op != nil { return {}, q.in_field(e_op, "op") }
	op, known := decode_op(name)
	if !known { return {}, fault("unknown op") }
	gen, e_gen := ranged(q.field_value(row, "inGen"), 0, 8, "generation outside the model alphabet")
	if e_gen != nil { return {}, q.in_field(e_gen, "inGen") }
	scope_name, e_scope := q.expect_string(q.field_value(row, "inOp"))
	if e_scope != nil { return {}, q.in_field(e_scope, "inOp") }
	scope, scope_known := decode_scope(scope_name)
	if !scope_known { return {}, fault("unknown scope") }
	rev, e_rev := ranged(q.field_value(row, "inRev"), 0, 13, "revision outside the model alphabet")
	if e_rev != nil { return {}, q.in_field(e_rev, "inRev") }
	ok, e_ok := q.expect_bool(q.field_value(row, "inOk"))
	if e_ok != nil { return {}, q.in_field(e_ok, "inOk") }
	switch op {
	case .Init, .Retire:
		if gen != 0 || scope != .None || rev != 0 || ok { return {}, fault("action carries an input it does not take") }
	case .Reserve, .Dispatch, .Reply:
		if scope != .None || rev != 0 || ok { return {}, fault("action carries an input it does not take") }
	case .Settle:
		if scope != .None || rev != 0 { return {}, fault("action carries an input it does not take") }
	case .Admit:
	}
	return Action{op = op, gen = u64(gen), scope = scope, rev = u64(rev), ok = ok}, nil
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

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s.accepted = cs.cs_init(&s.c, MODEL_OP, MODEL_GENERATION, MODEL_REVISION)
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	c := &s.c
	switch action.op {
	case .Init:     return false // init is only valid as the first state
	case .Reserve:  s.accepted = reserve(c, action.gen)
	case .Dispatch: s.accepted = dispatch(c, action.gen)
	case .Admit:    s.accepted = admit(c, action.gen, action.scope, action.rev, action.ok)
	case .Settle:   s.accepted = cs.cs_settle(c, action.gen, action.ok)
	case .Reply:    s.accepted = cs.cs_reply(c, action.gen)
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
		name            = "controlsession",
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
