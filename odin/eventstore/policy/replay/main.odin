package main

// ITF replay runner for odin/eventstore/policy/ledger.qnt.
//
// Trace text is untrusted data. Every operation name is decoded to an enum and
// every integer is range-checked against the model alphabet, so an unknown name
// or an out-of-range value is a decode fault with a fixed message.
//
// The runner rebuilds each state from the recorded inputs alone. Lock, owner,
// sink and slot bookkeeping is mirrored here from the design text. Every
// decision runs through the production procedures of odin/eventstore/policy:
// receive_decide, deliver_decide, settle_attempt, ack_decide and next_cursor.
// Expected fields are decoded on their own, compared and never written into the
// state. After every step the runner compares the decision, the effect, the
// lock owner, each slot (phase, token, generation, marker, receipt, sink,
// writes) and both cursors.
//
// Targeted mutants build this runner with -define:LEDGER_MUTANT=NAME. Each swaps
// one production decision for a defective one in mutant.odin, and replaying a
// correct trace through it must diverge.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../../vendor/raven/quint-odin"
import policy ".."

STATE_VARS := [?]string{"inp", "st", "acc"}
INP_FIELDS := [?]string{"op", "owner", "src", "pos", "eid", "tokOk", "flag"}
ST_FIELDS := [?]string{"c0", "c1", "a1", "a2", "a3", "b1", "b2", "b3", "lock", "held", "nextTok", "nextGen", "res", "eff"}
SLOT_FIELDS := [?]string{"eid", "ph", "pub", "tok", "gen", "rec", "sink", "writes"}
SLOT_NAMES := [?]string{"a1", "a2", "a3", "b1", "b2", "b3"}

Op :: enum u8 {
	Init, Receive, Deliver, Publish, Crash, Tamper, Ack,
}

Action :: struct {
	op:                Op,
	owner, src, pos:   int,
	eid:               int,
	tok_ok:            bool,
	flag:              int,
}

Slot :: struct {
	eid, ph:       int,
	pub:           bool,
	tok, gen:      int,
	rec:           bool,
	sink, writes:  int,
}

Obs :: struct {
	cursor:                  [2]int,
	slots:                   [2][3]Slot,
	lock, held:              int,
	next_tok, next_gen:      int,
	res, eff:                string,
}

State :: struct {
	obs:      Obs,
	accepted: bool,
}

Expected :: struct {
	accepted: bool,
	obs:      Obs,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "init": return .Init, true
	case "receive": return .Receive, true
	case "deliver": return .Deliver, true
	case "publish": return .Publish, true
	case "crash": return .Crash, true
	case "tamper": return .Tamper, true
	case "ack": return .Ack, true
	}
	return .Init, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Action, q.Decode_Error) {
	if e := q.require_exact_fields(row, STATE_VARS[:]); e != nil {return {}, e}
	inp, e_inp := q.expect_record(q.field_value(row, "inp"))
	if e_inp != nil {return {}, q.in_field(e_inp, "inp")}
	if e := q.require_exact_fields(inp, INP_FIELDS[:]); e != nil {return {}, q.in_field(e, "inp")}
	name, e_op := q.expect_string(q.field_value(inp, "op"))
	if e_op != nil {return {}, q.in_field(e_op, "op")}
	op, known := decode_op(name)
	if !known {return {}, fault("unknown op")}
	out := Action{op = op}
	err: q.Decode_Error
	out.owner, err = ranged(q.field_value(inp, "owner"), 0, 1, "owner outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "owner")}
	out.src, err = ranged(q.field_value(inp, "src"), 0, 1, "src outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "src")}
	out.pos, err = ranged(q.field_value(inp, "pos"), 0, 3, "pos outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "pos")}
	out.eid, err = ranged(q.field_value(inp, "eid"), 0, 2, "eid outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "eid")}
	out.tok_ok, err = q.expect_bool(q.field_value(inp, "tokOk"))
	if err != nil {return {}, q.in_field(err, "tokOk")}
	out.flag, err = ranged(q.field_value(inp, "flag"), 0, 2, "flag outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "flag")}
	switch op {
	case .Init:
	case .Receive:
		if out.pos < 1 || out.eid < 1 || out.flag > 1 {return {}, fault("receive input outside its alphabet")}
	case .Deliver, .Ack:
		if out.pos < 1 || out.eid < 1 || out.flag > 1 {return {}, fault("request input outside its alphabet")}
	case .Publish:
		if out.pos != 0 || out.eid != 0 || out.flag > 2 {return {}, fault("publish input outside its alphabet")}
	case .Crash:
		if out.pos != 0 || out.eid != 0 || out.flag > 1 {return {}, fault("crash input outside its alphabet")}
	case .Tamper:
		if out.pos < 1 || out.eid != 0 || (out.flag != 0 && out.flag != 2) {return {}, fault("tamper input outside its alphabet")}
	}
	return out, nil
}

decode_slot :: proc(v: q.Value) -> (s: Slot, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, SLOT_FIELDS[:]) or_return
	s.eid = ranged(q.field_value(rec, "eid"), 0, 2, "slot eid outside the model alphabet") or_return
	s.ph = ranged(q.field_value(rec, "ph"), 0, 3, "slot phase outside the model alphabet") or_return
	s.pub = q.expect_bool(q.field_value(rec, "pub")) or_return
	s.tok = ranged(q.field_value(rec, "tok"), 0, 1000, "slot token outside the model alphabet") or_return
	s.gen = ranged(q.field_value(rec, "gen"), 0, 1000, "slot generation outside the model alphabet") or_return
	s.rec = q.expect_bool(q.field_value(rec, "rec")) or_return
	s.sink = ranged(q.field_value(rec, "sink"), 0, 2, "slot sink outside the model alphabet") or_return
	s.writes = ranged(q.field_value(rec, "writes"), 0, 8, "slot writes outside the model alphabet") or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	r.accepted = q.expect_bool(q.field_value(row, "acc")) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	o := &r.obs
	o.cursor[0] = ranged(q.field_value(st, "c0"), 0, 3, "c0 outside the model alphabet") or_return
	o.cursor[1] = ranged(q.field_value(st, "c1"), 0, 3, "c1 outside the model alphabet") or_return
	for name, i in SLOT_NAMES {
		o.slots[i / 3][i % 3] = decode_slot(q.field_value(st, name)) or_return
	}
	o.lock = ranged(q.field_value(st, "lock"), -1, 1, "lock outside the model alphabet") or_return
	o.held = ranged(q.field_value(st, "held"), 0, 13, "held outside the model alphabet") or_return
	o.next_tok = ranged(q.field_value(st, "nextTok"), 1, 1000, "nextTok outside the model alphabet") or_return
	o.next_gen = ranged(q.field_value(st, "nextGen"), 1, 1000, "nextGen outside the model alphabet") or_return
	o.res = q.expect_string(q.field_value(st, "res")) or_return
	o.eff = q.expect_string(q.field_value(st, "eff")) or_return
	return
}

initial :: proc() -> Obs {
	return Obs{lock = -1, next_tok = 1, next_gen = 1, res = "init", eff = "none"}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s.obs = initial()
	s.accepted = true
	return true
}

find_pos :: proc(o: ^Obs, src, eid: int) -> int {
	for p in 1 ..= 3 {
		if o.slots[src][p - 1].eid == eid {return p}
	}
	return 0
}

open_count :: proc(o: ^Obs, src: int) -> int {
	n := 0
	for p in 0 ..< 3 {
		if o.slots[src][p].eid != 0 && o.slots[src][p].ph < 3 {n += 1}
	}
	return n
}

phase_of :: proc(ph: int) -> policy.Phase {
	return policy.Phase(ph)
}

done :: proc(s: ^State, res, eff: string, ok: bool) {
	s.obs.res, s.obs.eff = res, eff
	s.accepted = ok
}

receive_slug :: proc(v: policy.Receive_Verdict) -> string {
	switch v {
	case .Accept: return "accept"
	case .Duplicate: return "duplicate"
	case .Conflict: return "conflict"
	case .Overlap: return "overlap"
	case .Gap: return "gap"
	case .Exhausted: return "exhausted"
	case .Invalid: return "invalid"
	}
	return "invalid"
}

deliver_slug :: proc(v: policy.Deliver_Verdict) -> string {
	switch v {
	case .Refuse: return "refuse"
	case .Cancel: return "cancel"
	case .Issue: return "issue"
	case .Awaiting_Ack: return "awaiting_ack"
	case .Mark_Uncertain: return "mark_uncertain"
	case .Blocked: return "blocked"
	case .Confirmed: return "confirmed"
	}
	return "refuse"
}

ack_slug :: proc(v: policy.Ack_Verdict) -> string {
	switch v {
	case .Refuse: return "refuse"
	case .Not_Pending: return "not_pending"
	case .Missing: return "missing"
	case .Mismatch: return "mismatch"
	case .Cancel: return "cancel"
	case .Conflict: return "conflict"
	case .Confirm: return "confirm"
	case .Already: return "already"
	}
	return "refuse"
}

step_receive :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != -1 {done(s, "busy", "none", false); return}
	found := find_pos(o, a.src, a.eid)
	facts := policy.Receive_Facts{cursor = i64(o.cursor[a.src]), key_found = found != 0}
	facts.key_same = found != 0 && found == a.pos && a.flag == 0
	facts.position_held = found == 0 && o.slots[a.src][a.pos - 1].eid != 0
	facts.unsettled = open_count(o, a.src) > 0
	verdict := decide_receive(i64(a.pos), facts)
	if verdict != .Accept {
		done(s, receive_slug(verdict), "none", verdict == .Duplicate)
		return
	}
	o.slots[a.src][a.pos - 1] = Slot{eid = a.eid, tok = o.next_tok}
	o.next_tok += 1
	o.cursor[a.src] = cursor_after_receive(o.cursor[a.src], a.pos)
	done(s, "accept", "insert", true)
}

step_deliver :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != -1 {done(s, "busy", "none", false); return}
	p := find_pos(o, a.src, a.eid)
	if p == 0 {done(s, "unknown", "none", false); return}
	row := &o.slots[a.src][p - 1]
	verdict := decide_deliver(policy.Deliver_Facts{
		phase = phase_of(row.ph), published = row.pub, authorized = a.tok_ok && p == a.pos, cancelled = a.flag == 1,
	})
	#partial switch verdict {
	case .Issue:
		row.ph, row.gen = 1, o.next_gen
		o.lock, o.held, o.next_gen = a.owner, a.src * 10 + p, o.next_gen + 1
		done(s, "issue", "issue", true)
	case .Mark_Uncertain:
		row.ph = 2
		done(s, "mark_uncertain", "mark_uncertain", false)
	case:
		done(s, deliver_slug(verdict), "none", verdict == .Awaiting_Ack || verdict == .Confirmed)
	}
}

step_publish :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != a.owner || o.held == 0 {done(s, "no_owner", "none", false); return}
	row := &o.slots[o.held / 10][o.held % 10 - 1]
	attempt := policy.Attempt(a.flag)
	o.lock, o.held = -1, 0
	if decide_settle(attempt) == .Keep_Issued_Published {
		row.pub, row.sink, row.writes = true, 1, row.writes + 1
		done(s, "published", "marker", true)
		return
	}
	row.ph = 2
	done(s, "uncertain", "uncertain", false)
}

step_crash :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != a.owner || o.held == 0 {done(s, "idle", "none", false); return}
	row := &o.slots[o.held / 10][o.held % 10 - 1]
	if a.flag == 1 {row.sink = 1}
	row.writes += a.flag
	o.lock, o.held = -1, 0
	done(s, "crash", "none", true)
}

step_tamper :: proc(s: ^State, a: Action) {
	row := &s.obs.slots[a.src][a.pos - 1]
	if row.eid == 0 || row.sink == 0 {done(s, "idle", "none", false); return}
	row.sink = a.flag
	done(s, "tamper", "none", true)
}

step_ack :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != -1 {done(s, "busy", "none", false); return}
	p := find_pos(o, a.src, a.eid)
	if p == 0 {done(s, "unknown", "none", false); return}
	row := &o.slots[a.src][p - 1]
	auth := a.tok_ok && p == a.pos
	evidence := policy.Evidence.Missing
	if auth && (row.ph == 1 || row.ph == 2) {
		switch row.sink {
		case 1: evidence = .Verified
		case 2: evidence = .Mismatch
		}
	}
	verdict := decide_ack(policy.Ack_Facts{
		phase = phase_of(row.ph), authorized = auth, evidence = evidence,
		cursor = i64(o.cursor[a.src]), position = i64(p), cancelled = a.flag == 1,
	})
	if verdict != .Confirm {
		done(s, ack_slug(verdict), "none", verdict == .Already)
		return
	}
	next, ok := policy.next_cursor(i64(o.cursor[a.src]), i64(p))
	if !ok {
		done(s, "conflict", "none", false)
		return
	}
	row.ph, row.pub, row.rec = 3, true, true
	o.cursor[a.src] = int(next)
	done(s, "confirm", "confirm", true)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init: return false
	case .Receive: step_receive(s, a)
	case .Deliver: step_deliver(s, a)
	case .Publish: step_publish(s, a)
	case .Crash: step_crash(s, a)
	case .Tamper: step_tamper(s, a)
	case .Ack: step_ack(s, a)
	}
	return true
}

slot_text :: proc(x: Slot) -> string {
	return fmt.tprintf("eid=%d ph=%d pub=%v tok=%d gen=%d rec=%v sink=%d writes=%d", x.eid, x.ph, x.pub, x.tok, x.gen, x.rec, x.sink, x.writes)
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "acc", want.accepted, s.accepted)
	ok = q.check_field(diffs, "res", e.res, a.res) && ok
	ok = q.check_field(diffs, "eff", e.eff, a.eff) && ok
	ok = q.check_field(diffs, "c0", e.cursor[0], a.cursor[0]) && ok
	ok = q.check_field(diffs, "c1", e.cursor[1], a.cursor[1]) && ok
	for name, i in SLOT_NAMES {
		ok = q.check_field(diffs, name, slot_text(e.slots[i / 3][i % 3]), slot_text(a.slots[i / 3][i % 3])) && ok
	}
	ok = q.check_field(diffs, "lock", e.lock, a.lock) && ok
	ok = q.check_field(diffs, "held", e.held, a.held) && ok
	ok = q.check_field(diffs, "nextTok", e.next_tok, a.next_tok) && ok
	ok = q.check_field(diffs, "nextGen", e.next_gen, a.next_gen) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Receive: return "receive"
	case .Deliver: return "deliver"
	case .Publish: return "publish"
	case .Crash: return "crash"
	case .Tamper: return "tamper"
	case .Ack: return "ack"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "ledger",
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
