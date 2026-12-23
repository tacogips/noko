package main

// ITF replay runner for odin/workcontrol/workcontrol.qnt.
//
// Trace text is untrusted data. Every operation name and action name is decoded
// to an enum and every integer is range-checked against the model alphabet, so
// a marker string never reaches a diagnostic or production code. Applying an
// action calls only the production wc_* procedures with decoded inputs.
// Observables come from the production Grant value. Expected fields are decoded
// on their own, compared, and never written into the state.
//
// The targeted controls build this runner with -define:WC_MUTANT=NAME. The
// mutants are in mutant.odin and change one decision each: signature, revision,
// expiry, spend and confirmation. Replaying a correct witness through one must
// diverge.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import wc ".."

STATE_VARS := [?]string {
	"op", "inGen", "inAct", "inVer", "inRev", "inEnt", "inScope", "inProof", "inNow", "accepted",
	"attempts", "dispatches", "applies", "confirmed", "replies", "closed", "retired",
}

MUTANT :: #config(WC_MUTANT, "")

// The model constants of workcontrol.qnt. One model time unit is one second.
MODEL_GENERATION :: 7
MODEL_VERSION :: 5
MODEL_REVISION :: 3
MODEL_ACTION :: wc.Action.Accept
MODEL_ENTRY :: wc.Digest{0 = 1}
MODEL_DEADLINE_UNITS :: 10
UNIT_NS :: u64(1_000_000_000)

Op :: enum u8 {
	Init,
	Reserve,
	Dispatch,
	Apply,
	Settle,
	Reply,
	Retire,
}

State :: struct {
	g:        wc.Grant,
	accepted: bool,
}

Action :: struct {
	op:     Op,
	gen:    u64,
	act:    wc.Action,
	ver:    u64,
	rev:    u64,
	ent:    u8,
	scope:  bool,
	proof:  bool,
	now:    u64, // model time units
}

Expected :: struct {
	accepted:   bool,
	attempts:   u8,
	dispatches: u8,
	applies:    u8,
	confirmed:  u8,
	replies:    u8,
	closed:     bool,
	retired:    bool,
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
	case "apply":    return .Apply, true
	case "settle":   return .Settle, true
	case "reply":    return .Reply, true
	case "retire":   return .Retire, true
	}
	return .Init, false
}

decode_act :: proc(name: string) -> (wc.Action, bool) {
	switch name {
	case "None":   return .None, true
	case "Accept": return .Accept, true
	case "Reject": return .Reject, true
	case "Assign": return .Assign, true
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
	act_name, e_act := q.expect_string(q.field_value(row, "inAct"))
	if e_act != nil { return {}, q.in_field(e_act, "inAct") }
	act, act_known := decode_act(act_name)
	if !act_known { return {}, fault("unknown action") }
	ver, e_ver := ranged(q.field_value(row, "inVer"), 0, 6, "version outside the model alphabet")
	if e_ver != nil { return {}, q.in_field(e_ver, "inVer") }
	rev, e_rev := ranged(q.field_value(row, "inRev"), 0, 4, "revision outside the model alphabet")
	if e_rev != nil { return {}, q.in_field(e_rev, "inRev") }
	ent, e_ent := ranged(q.field_value(row, "inEnt"), 0, 2, "entry outside the model alphabet")
	if e_ent != nil { return {}, q.in_field(e_ent, "inEnt") }
	scope, e_scope := q.expect_bool(q.field_value(row, "inScope"))
	if e_scope != nil { return {}, q.in_field(e_scope, "inScope") }
	proof, e_proof := q.expect_bool(q.field_value(row, "inProof"))
	if e_proof != nil { return {}, q.in_field(e_proof, "inProof") }
	now, e_now := ranged(q.field_value(row, "inNow"), 0, 11, "time outside the model alphabet")
	if e_now != nil { return {}, q.in_field(e_now, "inNow") }
	bare := act == .None && ver == 0 && rev == 0 && ent == 0 && !scope
	switch op {
	case .Init, .Retire:
		if gen != 0 || !bare || proof || now != 0 { return {}, fault("action carries an input it does not take") }
	case .Reserve:
		if !bare || proof || now != 0 { return {}, fault("action carries an input it does not take") }
	case .Apply, .Reply:
		if !bare || proof { return {}, fault("action carries an input it does not take") }
	case .Settle:
		if !bare || now != 0 { return {}, fault("action carries an input it does not take") }
	case .Dispatch:
	}
	return Action{op = op, gen = u64(gen), act = act, ver = u64(ver), rev = u64(rev), ent = u8(ent), scope = scope, proof = proof, now = u64(now)}, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	r.attempts = u8(ranged(q.field_value(row, "attempts"), 0, 8, "count outside the model alphabet") or_return)
	r.dispatches = u8(ranged(q.field_value(row, "dispatches"), 0, 8, "count outside the model alphabet") or_return)
	r.applies = u8(ranged(q.field_value(row, "applies"), 0, 8, "count outside the model alphabet") or_return)
	r.confirmed = u8(ranged(q.field_value(row, "confirmed"), 0, 8, "count outside the model alphabet") or_return)
	r.replies = u8(ranged(q.field_value(row, "replies"), 0, 8, "count outside the model alphabet") or_return)
	r.closed = q.expect_bool(q.field_value(row, "closed")) or_return
	r.retired = q.expect_bool(q.field_value(row, "retired")) or_return
	return
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s.accepted = wc.wc_init(&s.g, MODEL_ACTION, MODEL_GENERATION, MODEL_VERSION, MODEL_REVISION, MODEL_ENTRY, 0, MODEL_DEADLINE_UNITS * UNIT_NS)
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	g := &s.g
	now := action.now * UNIT_NS
	switch action.op {
	case .Init:     return false // init is only valid as the first state
	case .Reserve:  s.accepted = wc.wc_reserve(g, action.gen)
	case .Dispatch:
		b := wc.Binding{action = action.act, version = action.ver, revision = action.rev, entry = wc.Digest{0 = action.ent}, scope_ok = action.scope, proof_ok = action.proof}
		s.accepted = dispatch(g, action.gen, b, now)
	case .Apply:    s.accepted = apply(g, action.gen, now)
	case .Settle:   s.accepted = settle(g, action.gen, action.proof)
	case .Reply:    s.accepted = reply(g, action.gen, now)
	case .Retire:   s.accepted = wc.wc_retire(g)
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	g := &s.g
	ok := q.check_field(diffs, "accepted", expected.accepted, s.accepted)
	ok = q.check_field(diffs, "attempts", expected.attempts, g.attempts) && ok
	ok = q.check_field(diffs, "dispatches", expected.dispatches, g.dispatches) && ok
	ok = q.check_field(diffs, "applies", expected.applies, g.applies) && ok
	ok = q.check_field(diffs, "confirmed", expected.confirmed, g.confirmed) && ok
	ok = q.check_field(diffs, "replies", expected.replies, g.replies) && ok
	ok = q.check_field(diffs, "closed", expected.closed, g.closed) && ok
	ok = q.check_field(diffs, "retired", expected.retired, g.retired) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init:     return "init"
	case .Reserve:  return "reserve"
	case .Dispatch: return "dispatch"
	case .Apply:    return "apply"
	case .Settle:   return "settle"
	case .Reply:    return "reply"
	case .Retire:   return "retire"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "workcontrol",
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
