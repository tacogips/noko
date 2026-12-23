package main

// ITF replay runner for odin/storage/model.qnt.
//
// Trace text is untrusted data. Every operation, verb, key, bucket, decision,
// phase and outcome decodes to an enum or a static table entry, and every
// integer is range-checked against the model alphabet. An unknown name or an
// out-of-range value is a decode fault with a fixed message.
//
// Applying an action calls the production decisions of odin/storage, which are
// `start` and `stop` over a real Grant, Request and Attempt. Actual observables
// come from that production state. Expected fields are decoded on their own,
// compared and never written into the state.
//
// The production package has no completion decision, so this runner holds the
// visible outcome rule beside it. That rule is the only logic here. It is
// checked against the model like the rest and is the target of the `late`
// mutant. The source mutants of the production decision are built by
// tests/storage_soko/proofs/check.py from a scratch copy of the package.
//
// Building with -define:ST_MUTANT=late publishes a late success.

import "core:mem"
import "core:os"
import "core:reflect"
import q "../../../vendor/raven/quint-odin"
import st ".."

STATE_VARS := [?]string {
	"op", "accepted", "dec", "inOk", "rVerb", "rKey", "rBucket", "rOwner", "rGen", "rLen", "rLimit",
	"gLive", "gGen", "gMask", "gMax", "phase", "stopped", "starts", "startGen", "outcome",
}

// The closed symbolic alphabets of the model.
KEYS := [?]string{"a/x", "a/x/y", "ab/x", "a", "b/x", "a/../b", "a/.soko", "a/", "a/b/", "ab/"}
BUCKETS := [?]string{"b", "c"}

MAX_GEN :: 8
MAX_OWNER :: 100
MAX_LEN :: 4000000
MAX_MASK :: 31
MAX_LIMIT :: 1000
MUTANT :: #config(ST_MUTANT, "")

Op :: enum u8 {
	Init,
	Issue,
	Revoke,
	Begin,
	Start,
	Cancel,
	Complete,
}

Phase :: enum u8 {
	None,
	Open,
	Started,
	Stopped,
	Done,
}

Outcome :: enum u8 {
	None,
	Success,
	Failed,
	Suppressed,
}

// The start decision of the current action, absent for every other action.
Dec :: struct {
	has: bool,
	d:   st.Decision,
}

State :: struct {
	grant:     st.Grant,
	req:       st.Request,
	att:       st.Attempt,
	live_att:  bool,
	done:      bool,
	outcome:   Outcome,
	start_gen: u64,
	accepted:  bool,
	dec:       Dec,
	in_ok:     bool,
}

Action :: struct {
	op:   Op,
	ok:   bool,
	mask: int,
	max:  int,
	req:  st.Request,
}

Expected :: struct {
	accepted:  bool,
	dec:       Dec,
	in_ok:     bool,
	verb:      st.Verb,
	key:       string,
	bucket:    string,
	owner:     int,
	gen:       int,
	length:    int,
	limit:     int,
	live:      bool,
	grant_gen: int,
	mask:      int,
	max:       int,
	phase:     Phase,
	stopped:   bool,
	starts:    int,
	start_gen: int,
	outcome:   Outcome,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi { return 0, fault(detail) }
	return x, nil
}

// Maps a trace string to its static table entry, so nothing borrows the trace.
lookup :: proc(v: q.Value, table: []string, detail: string) -> (out: string, err: q.Decode_Error) {
	s := q.expect_string(v) or_return
	for t in table {
		if t == s { return t, nil }
	}
	return "", fault(detail)
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init":     return .Init, true
	case "issue":    return .Issue, true
	case "revoke":   return .Revoke, true
	case "begin":    return .Begin, true
	case "start":    return .Start, true
	case "cancel":   return .Cancel, true
	case "complete": return .Complete, true
	}
	return .Init, false
}

decode_verb :: proc(name: string) -> (st.Verb, bool) {
	switch name {
	case "put":    return .Put, true
	case "get":    return .Get, true
	case "head":   return .Head, true
	case "list":   return .List, true
	case "delete": return .Delete, true
	}
	return .Get, false
}

decode_dec :: proc(v: q.Value) -> (out: Dec, err: q.Decode_Error) {
	name := q.expect_string(v) or_return
	if name == "None" { return {}, nil }
	d, ok := reflect.enum_from_name(st.Decision, name)
	if !ok { return {}, fault("unknown decision") }
	return Dec{true, d}, nil
}

decode_request :: proc(row: q.Record, a: mem.Allocator) -> (r: st.Request, err: q.Decode_Error) {
	vname := q.expect_string(q.field_value(row, "rVerb")) or_return
	verb, known := decode_verb(vname)
	if !known { return r, fault("unknown verb") }
	r.verb = verb
	r.name = lookup(q.field_value(row, "rKey"), KEYS[:], "unknown key") or_return
	r.bucket = lookup(q.field_value(row, "rBucket"), BUCKETS[:], "unknown bucket") or_return
	r.owner = u64(ranged(q.field_value(row, "rOwner"), 0, MAX_OWNER, "owner outside the model alphabet") or_return)
	r.generation = u64(ranged(q.field_value(row, "rGen"), 0, MAX_GEN, "generation outside the model alphabet") or_return)
	r.length = ranged(q.field_value(row, "rLen"), -1, MAX_LEN, "length outside the model alphabet") or_return
	r.limit = ranged(q.field_value(row, "rLimit"), 0, MAX_LIMIT, "limit outside the model alphabet") or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil { return {}, e }
	name, e_op := q.expect_string(q.field_value(row, "op"))
	if e_op != nil { return {}, q.in_field(e_op, "op") }
	op, known := decode_op(name)
	if !known { return {}, fault("unknown op") }
	ok, e_ok := q.expect_bool(q.field_value(row, "inOk"))
	if e_ok != nil { return {}, q.in_field(e_ok, "inOk") }
	if ok && op != .Complete { return {}, fault("action carries an input it does not take") }
	action := Action{op = op, ok = ok}
	switch op {
	case .Issue:
		mask, e_m := ranged(q.field_value(row, "gMask"), 0, MAX_MASK, "effect mask outside the model alphabet")
		if e_m != nil { return {}, q.in_field(e_m, "gMask") }
		mx, e_x := ranged(q.field_value(row, "gMax"), 0, MAX_LEN, "byte bound outside the model alphabet")
		if e_x != nil { return {}, q.in_field(e_x, "gMax") }
		action.mask, action.max = mask, mx
	case .Begin:
		req, e_r := decode_request(row, a)
		if e_r != nil { return {}, e_r }
		action.req = req
	case .Init, .Revoke, .Start, .Cancel, .Complete:
	}
	return action, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "accepted")) or_return
	r.dec = decode_dec(q.field_value(row, "dec")) or_return
	r.in_ok = q.expect_bool(q.field_value(row, "inOk")) or_return
	req := decode_request(row, a) or_return
	r.verb, r.key, r.bucket = req.verb, req.name, req.bucket
	r.owner, r.gen, r.length, r.limit = int(req.owner), int(req.generation), req.length, req.limit
	r.live = q.expect_bool(q.field_value(row, "gLive")) or_return
	r.grant_gen = ranged(q.field_value(row, "gGen"), 0, MAX_GEN, "generation outside the model alphabet") or_return
	r.mask = ranged(q.field_value(row, "gMask"), 0, MAX_MASK, "effect mask outside the model alphabet") or_return
	r.max = ranged(q.field_value(row, "gMax"), 0, MAX_LEN, "byte bound outside the model alphabet") or_return
	phase := q.expect_string(q.field_value(row, "phase")) or_return
	ok: bool
	r.phase, ok = reflect.enum_from_name(Phase, phase)
	if !ok { return r, fault("unknown phase") }
	r.stopped = q.expect_bool(q.field_value(row, "stopped")) or_return
	r.starts = ranged(q.field_value(row, "starts"), 0, MAX_GEN, "start count outside the model alphabet") or_return
	r.start_gen = ranged(q.field_value(row, "startGen"), 0, MAX_GEN, "generation outside the model alphabet") or_return
	outcome := q.expect_string(q.field_value(row, "outcome")) or_return
	r.outcome, ok = reflect.enum_from_name(Outcome, outcome)
	if !ok { return r, fault("unknown outcome") }
	return
}

verbs_from_mask :: proc(mask: int) -> st.Verbs {
	v: st.Verbs
	for x in st.Verb {
		if mask & (1 << uint(x)) != 0 { v += {x} }
	}
	return v
}

mask_of :: proc(v: st.Verbs) -> int {
	m := 0
	for x in st.Verb {
		if x in v { m |= 1 << uint(x) }
	}
	return m
}

// The trusted grant before the first issue. Its generation is zero and it is not live.
fresh_grant :: proc() -> st.Grant {
	return st.Grant{bucket = "b", prefix = "a/", owner = 7}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init { return false }
	s^ = {}
	s.grant = fresh_grant()
	s.req = st.Request{bucket = "b", name = "a/x", verb = .Get, owner = 7}
	s.accepted = true
	return true
}

phase_of :: proc(s: ^State) -> Phase {
	switch {
	case !s.live_att:      return .None
	case s.done:           return .Done
	case s.att.stopped:    return .Stopped
	case s.att.starts == 1: return .Started
	}
	return .Open
}

// The visible outcome of a completion. Only a live, matching, uncancelled
// started attempt may publish its result.
complete :: proc(s: ^State, ok: bool) -> bool {
	if !s.live_att || s.done || s.att.starts != 1 { return false }
	fresh := !s.att.stopped && s.grant.live && s.grant.generation == s.req.generation && s.start_gen == s.grant.generation
	when MUTANT == "late" {
		fresh = true
	}
	switch {
	case !fresh: s.outcome = .Suppressed
	case ok:     s.outcome = .Success
	case:        s.outcome = .Failed
	}
	s.done = true
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	s.dec = {}
	s.in_ok = action.ok
	switch action.op {
	case .Init:
		return false
	case .Issue:
		s.grant.generation += 1
		s.grant.live = true
		s.grant.verbs = verbs_from_mask(action.mask)
		s.grant.max_bytes = action.max
		s.accepted = true
	case .Revoke:
		s.accepted = s.grant.live
		s.grant.live = false
	case .Begin:
		s.req = action.req
		s.att = {}
		s.live_att = true
		s.done = false
		s.outcome = .None
		s.start_gen = 0
		s.accepted = true
	case .Start:
		if !s.live_att {
			s.accepted = false
		} else {
			d := st.start(&s.att, s.grant, s.req)
			s.dec = Dec{true, d}
			s.accepted = d == .Allow
			if s.accepted { s.start_gen = s.grant.generation }
		}
	case .Cancel:
		s.accepted = s.live_att && !s.done && !s.att.stopped
		if s.accepted { st.stop(&s.att) }
	case .Complete:
		s.accepted = complete(s, action.ok)
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "accepted", e.accepted, s.accepted)
	ok = q.check_field(diffs, "dec.has", e.dec.has, s.dec.has) && ok
	if e.dec.has && s.dec.has { ok = q.check_field(diffs, "dec", e.dec.d, s.dec.d) && ok }
	ok = q.check_field(diffs, "inOk", e.in_ok, s.in_ok) && ok
	ok = q.check_field(diffs, "rVerb", e.verb, s.req.verb) && ok
	ok = q.check_field(diffs, "rKey", e.key, s.req.name) && ok
	ok = q.check_field(diffs, "rBucket", e.bucket, s.req.bucket) && ok
	ok = q.check_field(diffs, "rOwner", e.owner, int(s.req.owner)) && ok
	ok = q.check_field(diffs, "rGen", e.gen, int(s.req.generation)) && ok
	ok = q.check_field(diffs, "rLen", e.length, s.req.length) && ok
	ok = q.check_field(diffs, "rLimit", e.limit, s.req.limit) && ok
	ok = q.check_field(diffs, "gLive", e.live, s.grant.live) && ok
	ok = q.check_field(diffs, "gGen", e.grant_gen, int(s.grant.generation)) && ok
	ok = q.check_field(diffs, "gMask", e.mask, mask_of(s.grant.verbs)) && ok
	ok = q.check_field(diffs, "gMax", e.max, s.grant.max_bytes) && ok
	ok = q.check_field(diffs, "phase", e.phase, phase_of(s)) && ok
	ok = q.check_field(diffs, "stopped", e.stopped, s.att.stopped) && ok
	ok = q.check_field(diffs, "starts", e.starts, s.att.starts) && ok
	ok = q.check_field(diffs, "startGen", e.start_gen, int(s.start_gen)) && ok
	ok = q.check_field(diffs, "outcome", e.outcome, s.outcome) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init:     return "init"
	case .Issue:    return "issue"
	case .Revoke:   return "revoke"
	case .Begin:    return "begin"
	case .Start:    return "start"
	case .Cancel:   return "cancel"
	case .Complete: return "complete"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "storage",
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
