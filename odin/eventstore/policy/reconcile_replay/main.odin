package main

// ITF replay runner for odin/eventstore/policy/reconcile.qnt.
//
// Trace text is untrusted data. Every operation name is decoded to an enum and
// every integer is range-checked against the model alphabet, so an unknown name
// or an out-of-range value is a decode fault with a fixed message.
//
// The runner rebuilds each state from the recorded inputs alone. Lock, owner,
// attempt history, final leaf, staging and the persisted reconciliation results
// are mirrored here from the design text. The two source bindings are parsed
// from text by the production parser. Every decision runs through the public
// production procedures of odin/eventstore/policy: bound_receive_decide,
// bound_gate, deliver_decide, settle_attempt, ack_decide, next_cursor,
// zero_effects and reconcile_decide. Expected fields are decoded on their own,
// compared and never written into the state. After every step the runner
// compares the verdict, the effect, the binding, the lock owner, each slot
// (phase, revision, token, attempts, arm state, markers, links, final leaf,
// staging, receipt, quarantine, waiter, grants, first fault), the persisted
// results and both cursors.
//
// Before any trace the runner checks fixed boundary vectors straight against
// the production procedures: signed 64-bit maxima, binding parsing and the
// zero-effects conjunction. A failing vector exits 1 without naming a step.
//
// Targeted mutants build this runner with -define:RECONCILE_MUTANT=NAME. Each
// swaps one production decision for a defective one in mutant.odin, and
// replaying a correct trace through it must diverge at a named step.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../../vendor/raven/quint-odin"
import policy ".."

STATE_VARS := [?]string{"inp", "st", "acc"}
INP_FIELDS := [?]string{"op", "owner", "src", "pos", "eid", "tokOk", "sink", "rev", "act", "flag", "unk", "solo"}
ST_FIELDS := [?]string{
	"c0", "c1", "a1", "a2", "a3", "b1", "b2", "b3", "lock", "held", "nextTok", "hist", "adv",
	"bnd0", "bnd1", "res", "eff", "rres", "rrev",
}
SLOT_FIELDS := [?]string{
	"eid", "ph", "rev", "tok", "att", "armd", "pubd", "own", "arm", "pub",
	"links", "fin", "stage", "rec", "quar", "wait", "grants", "gfx", "fault",
}
HIST_FIELDS := [?]string{"src", "eid", "irev", "act", "sink", "res", "nrev"}
SLOT_NAMES := [?]string{"a1", "a2", "a3", "b1", "b2", "b3"}

// The two immutable bindings of the model, parsed by production code.
BIND_TEXT := [2]string{"alpha=local-sink-1,skip", "beta=local-sink-2,queue"}
MODE_NAMES := [?]string{"skip", "queue"}

NO_OWNER :: -1
FAULT_NONE :: "none"

Op :: enum u8 {
	Init, Receive, Deliver, Stage, Arm, Link, Publish, Crash, Tamper, Ack, Reconcile,
}

Action :: struct {
	op:                    Op,
	owner, src, pos, eid:  int,
	tok_ok:                bool,
	sink, rev, act, flag:  int,
	unk, solo:             bool,
}

Slot :: struct {
	eid, ph, rev, tok:                int,
	att, armd, pubd, own, arm:        int,
	pub:                              bool,
	links, fin:                       int,
	stage, rec, quar, wait:           bool,
	grants, gfx:                      int,
	fault:                            string,
}

EMPTY_SLOT :: Slot{own = NO_OWNER, fault = FAULT_NONE}

Hist :: struct {
	src, eid, irev, act, sink: int,
	res:                       string,
	nrev:                      int,
}

Obs :: struct {
	cursor:                [2]int,
	slots:                 [2][3]Slot,
	lock, held, next_tok:  int,
	adv:                   bool,
	bind:                  [2]string,
	res, eff, rres:        string,
	rrev:                  int,
}

State :: struct {
	obs:      Obs,
	accepted: bool,
	hist:     [dynamic]Hist,
	binding:  [2]policy.Binding,
}

Expected :: struct {
	accepted: bool,
	obs:      Obs,
	hist:     []Hist,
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
	case "stage": return .Stage, true
	case "arm": return .Arm, true
	case "link": return .Link, true
	case "publish": return .Publish, true
	case "crash": return .Crash, true
	case "tamper": return .Tamper, true
	case "ack": return .Ack, true
	case "reconcile": return .Reconcile, true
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
	out.eid, err = ranged(q.field_value(inp, "eid"), 0, 3, "eid outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "eid")}
	out.tok_ok, err = q.expect_bool(q.field_value(inp, "tokOk"))
	if err != nil {return {}, q.in_field(err, "tokOk")}
	out.sink, err = ranged(q.field_value(inp, "sink"), 0, 1, "sink outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "sink")}
	out.rev, err = ranged(q.field_value(inp, "rev"), 0, 1000, "rev outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "rev")}
	out.act, err = ranged(q.field_value(inp, "act"), 0, 1, "act outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "act")}
	out.flag, err = ranged(q.field_value(inp, "flag"), 0, 2, "flag outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "flag")}
	out.unk, err = q.expect_bool(q.field_value(inp, "unk"))
	if err != nil {return {}, q.in_field(err, "unk")}
	out.solo, err = q.expect_bool(q.field_value(inp, "solo"))
	if err != nil {return {}, q.in_field(err, "solo")}
	switch op {
	case .Init:
	case .Receive:
		if out.pos < 1 || out.eid < 1 || out.flag > 1 {return {}, fault("receive input outside its alphabet")}
	case .Deliver, .Ack, .Reconcile:
		if out.pos < 1 || out.eid < 1 || out.flag > 1 {return {}, fault("request input outside its alphabet")}
	case .Stage, .Arm, .Link, .Crash:
		if out.pos != 0 || out.eid != 0 {return {}, fault("owner input outside its alphabet")}
	case .Publish:
		if out.pos != 0 || out.eid != 0 {return {}, fault("publish input outside its alphabet")}
	case .Tamper:
		if out.pos < 1 || out.eid != 0 || (out.flag != 0 && out.flag != 2) {return {}, fault("tamper input outside its alphabet")}
	}
	return out, nil
}

decode_slot :: proc(v: q.Value) -> (s: Slot, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, SLOT_FIELDS[:]) or_return
	s.eid = ranged(q.field_value(rec, "eid"), 0, 3, "slot eid outside the model alphabet") or_return
	s.ph = ranged(q.field_value(rec, "ph"), 0, 3, "slot phase outside the model alphabet") or_return
	s.rev = ranged(q.field_value(rec, "rev"), 0, 1000, "slot revision outside the model alphabet") or_return
	s.tok = ranged(q.field_value(rec, "tok"), 0, 1000, "slot token outside the model alphabet") or_return
	s.att = ranged(q.field_value(rec, "att"), 0, 64, "slot attempts outside the model alphabet") or_return
	s.armd = ranged(q.field_value(rec, "armd"), 0, 64, "slot armed count outside the model alphabet") or_return
	s.pubd = ranged(q.field_value(rec, "pubd"), 0, 64, "slot published count outside the model alphabet") or_return
	s.own = ranged(q.field_value(rec, "own"), NO_OWNER, 1, "slot owner outside the model alphabet") or_return
	s.arm = ranged(q.field_value(rec, "arm"), 0, 2, "slot arm state outside the model alphabet") or_return
	s.pub = q.expect_bool(q.field_value(rec, "pub")) or_return
	s.links = ranged(q.field_value(rec, "links"), 0, 64, "slot links outside the model alphabet") or_return
	s.fin = ranged(q.field_value(rec, "fin"), 0, 2, "slot final leaf outside the model alphabet") or_return
	s.stage = q.expect_bool(q.field_value(rec, "stage")) or_return
	s.rec = q.expect_bool(q.field_value(rec, "rec")) or_return
	s.quar = q.expect_bool(q.field_value(rec, "quar")) or_return
	s.wait = q.expect_bool(q.field_value(rec, "wait")) or_return
	s.grants = ranged(q.field_value(rec, "grants"), 0, 64, "slot grants outside the model alphabet") or_return
	s.gfx = ranged(q.field_value(rec, "gfx"), 0, 64, "slot grant effects outside the model alphabet") or_return
	s.fault = q.expect_string(q.field_value(rec, "fault")) or_return
	return
}

decode_hist :: proc(v: q.Value) -> (h: Hist, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, HIST_FIELDS[:]) or_return
	h.src = ranged(q.field_value(rec, "src"), 0, 1, "history source outside the model alphabet") or_return
	h.eid = ranged(q.field_value(rec, "eid"), 1, 3, "history event outside the model alphabet") or_return
	h.irev = ranged(q.field_value(rec, "irev"), 0, 1000, "history revision outside the model alphabet") or_return
	h.act = ranged(q.field_value(rec, "act"), 0, 1, "history action outside the model alphabet") or_return
	h.sink = ranged(q.field_value(rec, "sink"), 0, 1, "history sink outside the model alphabet") or_return
	h.res = q.expect_string(q.field_value(rec, "res")) or_return
	h.nrev = ranged(q.field_value(rec, "nrev"), 0, 1000, "history result revision outside the model alphabet") or_return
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
	o.lock = ranged(q.field_value(st, "lock"), NO_OWNER, 1, "lock outside the model alphabet") or_return
	o.held = ranged(q.field_value(st, "held"), 0, 13, "held outside the model alphabet") or_return
	o.next_tok = ranged(q.field_value(st, "nextTok"), 1, 1000, "nextTok outside the model alphabet") or_return
	items := q.expect_list(q.field_value(st, "hist")) or_return
	r.hist = make([]Hist, len(items), a)
	for item, i in items {
		r.hist[i] = decode_hist(item) or_return
	}
	o.adv = q.expect_bool(q.field_value(st, "adv")) or_return
	o.bind[0] = q.expect_string(q.field_value(st, "bnd0")) or_return
	o.bind[1] = q.expect_string(q.field_value(st, "bnd1")) or_return
	o.res = q.expect_string(q.field_value(st, "res")) or_return
	o.eff = q.expect_string(q.field_value(st, "eff")) or_return
	o.rres = q.expect_string(q.field_value(st, "rres")) or_return
	o.rrev = ranged(q.field_value(st, "rrev"), 0, 1000, "rrev outside the model alphabet") or_return
	return
}

initial :: proc() -> Obs {
	o := Obs{lock = NO_OWNER, next_tok = 1, res = "init", eff = "none", rres = "none"}
	for src in 0 ..< 2 {
		for pos in 0 ..< 3 {
			o.slots[src][pos] = EMPTY_SLOT
		}
	}
	return o
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	for text, i in BIND_TEXT {
		parsed, ok := policy.parse_binding(text)
		if !ok {return false}
		s.binding[i] = parsed
	}
	clear(&s.hist)
	s.obs = initial()
	s.accepted = true
	return true
}

bind_text :: proc(b: policy.Binding) -> string {
	mode := "?"
	for name in MODE_NAMES {
		if parsed, ok := policy.parse_source_policy(name); ok && parsed == b.mode {
			mode = name
		}
	}
	return fmt.tprintf("%s,%s", policy.sink_name(b.sink), mode)
}

find_pos :: proc(o: ^Obs, src, eid: int) -> int {
	for p in 1 ..= 3 {
		if o.slots[src][p - 1].eid == eid {return p}
	}
	return 0
}

head_count :: proc(o: ^Obs, src: int) -> int {
	n := 0
	for p in 0 ..< 3 {
		x := o.slots[src][p]
		if x.eid != 0 && x.ph < 3 && !x.wait {n += 1}
	}
	return n
}

wait_count :: proc(o: ^Obs, src: int) -> int {
	n := 0
	for p in 0 ..< 3 {
		if o.slots[src][p].wait {n += 1}
	}
	return n
}

source_quarantined :: proc(o: ^Obs, src: int) -> bool {
	for p in 0 ..< 3 {
		if o.slots[src][p].quar {return true}
	}
	return false
}

phase_of :: proc(ph: int) -> policy.Phase {
	return policy.Phase(ph)
}

evidence_of :: proc(fin: int) -> policy.Evidence {
	switch fin {
	case 0: return .Missing
	case 1: return .Verified
	}
	return .Mismatch
}

sink_matches :: proc(s: ^State, src, sink: int) -> bool {
	return sink == int(s.binding[src].sink)
}

done :: proc(s: ^State, res, eff: string, ok: bool) {
	s.obs.res, s.obs.eff = res, eff
	s.accepted = ok
}

receive_slug :: proc(v: policy.Bound_Receive_Verdict) -> string {
	switch v {
	case .Accept: return "accept"
	case .Accept_Waiting: return "accept_waiting"
	case .Duplicate: return "duplicate"
	case .Conflict: return "conflict"
	case .Overlap: return "overlap"
	case .Gap: return "gap"
	case .Exhausted: return "exhausted"
	case .Invalid: return "invalid"
	case .Quarantined: return "quarantined"
	}
	return "invalid"
}

gate_slug :: proc(v: policy.Gate_Verdict) -> string {
	switch v {
	case .Refuse: return "refuse"
	case .Stale: return "stale"
	case .Wrong_Sink: return "wrong_sink"
	case .Quarantined: return "quarantined"
	case .Not_Head: return "not_head"
	case .Pass: return "pass"
	}
	return "refuse"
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

reconcile_slug :: proc(v: policy.Reconcile_Verdict) -> string {
	switch v {
	case .Refuse: return "refuse"
	case .Unsupported: return "unsupported"
	case .Stale: return "stale"
	case .Wrong_Sink: return "wrong_sink"
	case .Not_Uncertain: return "not_uncertain"
	case .Cancel: return "cancel"
	case .Grant_Retry: return "grant_retry"
	case .Seal_Quarantine: return "seal_quarantine"
	case .Remain_Uncertain: return "remain_uncertain"
	}
	return "refuse"
}

step_receive :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != NO_OWNER {done(s, "busy", "none", false); return}
	found := find_pos(o, a.src, a.eid)
	facts := policy.Bound_Receive_Facts{
		cursor        = i64(o.cursor[a.src]),
		mode          = s.binding[a.src].mode,
		key_found     = found != 0,
		key_same      = found != 0 && found == a.pos && a.flag == 0,
		position_held = found == 0 && o.slots[a.src][a.pos - 1].eid != 0,
		quarantined   = source_quarantined(o, a.src),
		head          = head_count(o, a.src) > 0,
		waiter        = wait_count(o, a.src) > 0,
	}
	verdict := decide_receive(i64(a.pos), facts)
	#partial switch verdict {
	case .Accept, .Accept_Waiting:
		o.slots[a.src][a.pos - 1] = Slot{eid = a.eid, tok = o.next_tok, rev = 1, own = NO_OWNER, fault = FAULT_NONE, wait = verdict == .Accept_Waiting}
		o.next_tok += 1
		done(s, receive_slug(verdict), "insert", true)
	case:
		done(s, receive_slug(verdict), "none", verdict == .Duplicate)
	}
}

// The checks shared by deliver and ack. A confirmed row accepts a read-only repeat.
gate_for :: proc(s: ^State, a: Action, row: ^Slot, p: int) -> (policy.Gate_Verdict, bool) {
	auth := a.tok_ok && p == a.pos
	verdict := decide_gate(policy.Gate_Facts{
		authorized  = auth,
		revision_ok = a.rev == row.rev || row.ph == 3,
		sink_ok     = sink_matches(s, a.src, a.sink),
		quarantined = source_quarantined(&s.obs, a.src),
		waiting     = row.wait,
	})
	return verdict, auth
}

step_deliver :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != NO_OWNER {done(s, "busy", "none", false); return}
	p := find_pos(o, a.src, a.eid)
	if p == 0 {done(s, "unknown", "none", false); return}
	row := &o.slots[a.src][p - 1]
	gate, auth := gate_for(s, a, row, p)
	if gate != .Pass {
		done(s, gate_slug(gate), "none", false)
		return
	}
	verdict := decide_deliver(policy.Deliver_Facts{
		phase = phase_of(row.ph), published = row.pub, authorized = auth, cancelled = a.flag == 1,
	})
	#partial switch verdict {
	case .Issue:
		row.ph, row.att, row.own, row.arm, row.pub = 1, row.att + 1, a.owner, 0, false
		row.rev += 1
		o.lock, o.held = a.owner, a.src * 10 + p
		done(s, "issue", "issue", true)
	case .Mark_Uncertain:
		row.ph, row.own = 2, NO_OWNER
		row.rev += 1
		if row.fault == FAULT_NONE {row.fault = "owner_lost"}
		done(s, "mark_uncertain", "mark_uncertain", false)
	case:
		done(s, deliver_slug(verdict), "none", verdict == .Awaiting_Ack || verdict == .Confirmed)
	}
}

held_row :: proc(o: ^Obs) -> ^Slot {
	return &o.slots[o.held / 10][o.held % 10 - 1]
}

owns_lock :: proc(o: ^Obs, owner: int) -> bool {
	return o.lock == owner && o.held != 0
}

step_stage :: proc(s: ^State, a: Action) {
	o := &s.obs
	if !owns_lock(o, a.owner) {done(s, "no_owner", "none", false); return}
	row := held_row(o)
	if row.stage || row.arm != 0 {done(s, "invalid", "none", false); return}
	row.stage = true
	done(s, "stage", "stage", true)
}

step_arm :: proc(s: ^State, a: Action) {
	o := &s.obs
	if !owns_lock(o, a.owner) {done(s, "no_owner", "none", false); return}
	row := held_row(o)
	if !row.stage || row.arm != 0 {done(s, "invalid", "none", false); return}
	row.arm = 1
	row.armd += 1
	done(s, "arm", "arm", true)
}

step_link :: proc(s: ^State, a: Action) {
	o := &s.obs
	if !owns_lock(o, a.owner) {done(s, "no_owner", "none", false); return}
	row := held_row(o)
	if row.arm != 1 {done(s, "unarmed", "none", false); return}
	row.arm, row.fin, row.stage = 2, 1, false
	row.links += 1
	done(s, "link", "link", true)
}

step_publish :: proc(s: ^State, a: Action) {
	o := &s.obs
	if !owns_lock(o, a.owner) {done(s, "no_owner", "none", false); return}
	row := held_row(o)
	attempt := policy.Attempt(a.flag)
	if attempt == .Published && row.arm != 2 {done(s, "unlinked", "none", false); return}
	o.lock, o.held = NO_OWNER, 0
	row.own = NO_OWNER
	row.rev += 1
	if decide_settle(attempt) == .Keep_Issued_Published {
		row.pub = true
		row.pubd += 1
		done(s, "published", "marker", true)
		return
	}
	row.ph = 2
	if row.fault == FAULT_NONE {row.fault = "failed" if attempt == .Failed else "interrupted"}
	done(s, "uncertain", "uncertain", false)
}

step_crash :: proc(s: ^State, a: Action) {
	o := &s.obs
	if !owns_lock(o, a.owner) {done(s, "idle", "none", false); return}
	o.lock, o.held = NO_OWNER, 0
	done(s, "crash", "none", true)
}

step_tamper :: proc(s: ^State, a: Action) {
	row := &s.obs.slots[a.src][a.pos - 1]
	if row.eid == 0 || row.fin == 0 {done(s, "idle", "none", false); return}
	row.fin = a.flag
	done(s, "tamper", "none", true)
}

step_ack :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != NO_OWNER {done(s, "busy", "none", false); return}
	p := find_pos(o, a.src, a.eid)
	if p == 0 {done(s, "unknown", "none", false); return}
	row := &o.slots[a.src][p - 1]
	gate, auth := gate_for(s, a, row, p)
	if gate != .Pass {
		done(s, gate_slug(gate), "none", false)
		return
	}
	evidence := policy.Evidence.Missing
	if row.ph == 1 || row.ph == 2 {
		evidence = evidence_of(row.fin)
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
	row.ph, row.pub, row.rec, row.own = 3, true, true, NO_OWNER
	row.rev += 1
	o.cursor[a.src] = int(next)
	// The waiting successor is promoted in the same commit.
	if p < 3 {
		waiter := &o.slots[a.src][p]
		if waiter.eid != 0 && waiter.wait {
			waiter.wait = false
			waiter.rev += 1
		}
	}
	done(s, "confirm", "confirm", true)
}

step_reconcile :: proc(s: ^State, a: Action) {
	o := &s.obs
	if o.lock != NO_OWNER {done(s, "busy", "none", false); return}
	p := find_pos(o, a.src, a.eid)
	if p == 0 {done(s, "unknown", "none", false); return}
	row := &o.slots[a.src][p - 1]
	action := policy.Reconcile_Action(a.act)
	auth := a.tok_ok && p == a.pos
	if !auth {
		verdict := decide_reconcile(action, policy.Reconcile_Facts{format = .Bound_V2, authorized = false})
		done(s, reconcile_slug(verdict), "none", false)
		return
	}
	// An accepted result is looked up by event and input revision after
	// authentication. An exact repeat returns the historical result.
	for entry in s.hist {
		if entry.src != a.src || entry.eid != a.eid || entry.irev != a.rev {continue}
		if entry.act == a.act && entry.sink == a.sink {
			done(s, "duplicate", "none", true)
			o.rres, o.rrev = entry.res, entry.nrev
		} else {
			done(s, "conflict", "none", false)
		}
		return
	}
	history := policy.History_Facts{
		attempts   = i64(row.att),
		armed      = i64(row.armd),
		published  = i64(row.pubd),
		open       = 1 if row.own != NO_OWNER else 0,
		receipt    = row.rec,
		stage      = row.stage,
		consistent = true,
		custody    = a.solo,
	}
	verdict := decide_reconcile(action, policy.Reconcile_Facts{
		format       = .Bound_V2,
		phase        = phase_of(row.ph),
		authorized   = auth,
		revision_ok  = a.rev == row.rev,
		sink_ok      = sink_matches(s, a.src, a.sink),
		evidence     = evidence_of(row.fin),
		known        = !a.unk,
		zero_effects = decide_zero(history),
		quarantined  = row.quar,
		cancelled    = a.flag == 1,
	})
	slug := reconcile_slug(verdict)
	#partial switch verdict {
	case .Grant_Retry:
		row.ph = 0
		row.rev += 1
		row.grants += 1
		row.gfx = row.links + row.armd + row.pubd
		append(&s.hist, Hist{src = a.src, eid = a.eid, irev = a.rev, act = a.act, sink = a.sink, res = slug, nrev = row.rev})
		done(s, slug, "grant", true)
	case .Seal_Quarantine:
		row.quar = true
		row.rev += 1
		append(&s.hist, Hist{src = a.src, eid = a.eid, irev = a.rev, act = a.act, sink = a.sink, res = slug, nrev = row.rev})
		done(s, slug, "seal", true)
	case:
		done(s, slug, "none", false)
	}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if a.op == .Init {return false}
	before := s.obs.cursor
	s.obs.rres, s.obs.rrev = "none", 0
	switch a.op {
	case .Init: return false
	case .Receive: step_receive(s, a)
	case .Deliver: step_deliver(s, a)
	case .Stage: step_stage(s, a)
	case .Arm: step_arm(s, a)
	case .Link: step_link(s, a)
	case .Publish: step_publish(s, a)
	case .Crash: step_crash(s, a)
	case .Tamper: step_tamper(s, a)
	case .Ack: step_ack(s, a)
	case .Reconcile: step_reconcile(s, a)
	}
	s.obs.adv = before != s.obs.cursor
	return true
}

slot_text :: proc(x: Slot) -> string {
	return fmt.tprintf(
		"eid=%d ph=%d rev=%d tok=%d att=%d armd=%d pubd=%d own=%d arm=%d pub=%v links=%d fin=%d stage=%v rec=%v quar=%v wait=%v grants=%d gfx=%d fault=%s",
		x.eid, x.ph, x.rev, x.tok, x.att, x.armd, x.pubd, x.own, x.arm, x.pub, x.links, x.fin, x.stage, x.rec, x.quar, x.wait, x.grants, x.gfx, x.fault,
	)
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "acc", want.accepted, s.accepted)
	ok = q.check_field(diffs, "res", e.res, a.res) && ok
	ok = q.check_field(diffs, "eff", e.eff, a.eff) && ok
	ok = q.check_field(diffs, "rres", e.rres, a.rres) && ok
	ok = q.check_field(diffs, "rrev", e.rrev, a.rrev) && ok
	ok = q.check_field(diffs, "adv", e.adv, a.adv) && ok
	ok = q.check_field(diffs, "c0", e.cursor[0], a.cursor[0]) && ok
	ok = q.check_field(diffs, "c1", e.cursor[1], a.cursor[1]) && ok
	for name, i in SLOT_NAMES {
		ok = q.check_field(diffs, name, slot_text(e.slots[i / 3][i % 3]), slot_text(a.slots[i / 3][i % 3])) && ok
	}
	ok = q.check_field(diffs, "lock", e.lock, a.lock) && ok
	ok = q.check_field(diffs, "held", e.held, a.held) && ok
	ok = q.check_field(diffs, "nextTok", e.next_tok, a.next_tok) && ok
	ok = q.check_field(diffs, "bnd0", e.bind[0], bind_text(s.binding[0])) && ok
	ok = q.check_field(diffs, "bnd1", e.bind[1], bind_text(s.binding[1])) && ok
	ok = q.check_list(diffs, "hist", want.hist, s.hist[:]) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Receive: return "receive"
	case .Deliver: return "deliver"
	case .Stage: return "stage"
	case .Arm: return "arm"
	case .Link: return "link"
	case .Publish: return "publish"
	case .Crash: return "crash"
	case .Tamper: return "tamper"
	case .Ack: return "ack"
	case .Reconcile: return "reconcile"
	}
	return "?"
}

cleanup :: proc(s: ^State) {
	delete(s.hist)
}

// ---------------------------------------------------------------------------
// Boundary vectors, straight against the production procedures.
// ---------------------------------------------------------------------------

Vectors :: struct {
	failed: int,
}

expect :: proc(v: ^Vectors, cond: bool, name: string) {
	if !cond {
		v.failed += 1
		fmt.eprintfln("vector failed: %s", name)
	}
}

ID_LIST := [17]string{
	"s00", "s01", "s02", "s03", "s04", "s05", "s06", "s07", "s08", "s09", "s10", "s11", "s12", "s13", "s14", "s15", "s16",
}

vectors :: proc() -> bool {
	v: Vectors
	top := max(i64)

	// Signed bounds before every increment.
	expect(&v, policy.bound_receive_decide(top, {cursor = top}) == .Exhausted, "receive at the maximum cursor is exhausted")
	expect(&v, policy.bound_receive_decide(top, {cursor = top - 1, mode = .Queue, head = true}) == .Exhausted, "waiter past maximum is exhausted")
	expect(&v, policy.bound_receive_decide(top, {cursor = top - 2, mode = .Queue, head = true}) == .Accept_Waiting, "waiter at the maximum fits")
	expect(&v, policy.bound_receive_decide(top, {cursor = top - 1}) == .Accept, "last position is accepted")
	expect(&v, policy.bound_receive_decide(0, {}) == .Invalid, "position zero is invalid")
	expect(&v, policy.bound_receive_decide(1, {cursor = -1}) == .Invalid, "negative cursor is invalid")
	expect(&v, policy.bound_receive_decide(2, {cursor = 0}) == .Gap, "a hole is refused")
	expect(&v, policy.bound_receive_decide(3, {cursor = 0, mode = .Queue, head = true}) == .Gap, "queue gap behind the head is refused")
	next, ok := policy.next_cursor(top - 1, top)
	expect(&v, ok && next == top, "cursor reaches the maximum")
	_, ok = policy.next_cursor(top, top)
	expect(&v, !ok, "cursor never wraps")
	_, ok = policy.next_cursor(0, 2)
	expect(&v, !ok, "cursor skips no position")
	_, ok = policy.next_cursor(-1, 0)
	expect(&v, !ok, "negative cursor is refused")

	// Exact duplicates and conflicts come before quarantine and overlap.
	expect(&v, policy.bound_receive_decide(1, {key_found = true, key_same = true, quarantined = true, head = true}) == .Duplicate, "duplicate beats quarantine")
	expect(&v, policy.bound_receive_decide(1, {key_found = true, quarantined = true}) == .Conflict, "conflict beats quarantine")
	expect(&v, policy.bound_receive_decide(1, {position_held = true, head = true}) == .Conflict, "held position conflicts")
	expect(&v, policy.bound_receive_decide(1, {quarantined = true}) == .Quarantined, "quarantine blocks the source")
	expect(&v, policy.bound_receive_decide(2, {mode = .Skip, head = true}) == .Overlap, "skip refuses overlap")
	expect(&v, policy.bound_receive_decide(2, {cursor = 0, mode = .Queue, head = true, waiter = true}) == .Overlap, "queue admits one waiter")

	// The gate order.
	expect(&v, policy.bound_gate({}) == .Refuse, "gate without authority refuses")
	expect(&v, policy.bound_gate({authorized = true}) == .Stale, "gate stale revision")
	expect(&v, policy.bound_gate({authorized = true, revision_ok = true}) == .Wrong_Sink, "gate wrong sink")
	expect(&v, policy.bound_gate({authorized = true, revision_ok = true, sink_ok = true, quarantined = true}) == .Quarantined, "gate quarantine")
	expect(&v, policy.bound_gate({authorized = true, revision_ok = true, sink_ok = true, waiting = true}) == .Not_Head, "gate waiter")
	expect(&v, policy.bound_gate({authorized = true, revision_ok = true, sink_ok = true}) == .Pass, "gate pass")

	// Zero effects need every clause.
	base := policy.History_Facts{attempts = 1, consistent = true, custody = true}
	expect(&v, policy.zero_effects(base), "zero effects base")
	f := base
	f.attempts = 0
	expect(&v, !policy.zero_effects(f), "no attempt is no proof")
	f = base
	f.armed = 1
	expect(&v, !policy.zero_effects(f), "armed history is an effect")
	f = base
	f.published = 1
	expect(&v, !policy.zero_effects(f), "publication is an effect")
	f = base
	f.open = 1
	expect(&v, !policy.zero_effects(f), "an open owner is an effect")
	f = base
	f.receipt = true
	expect(&v, !policy.zero_effects(f), "a receipt is an effect")
	f = base
	f.stage = true
	expect(&v, !policy.zero_effects(f), "a staged leftover is an effect")
	f = base
	f.consistent = false
	expect(&v, !policy.zero_effects(f), "inconsistent history is unknown")
	f = base
	f.custody = false
	expect(&v, !policy.zero_effects(f), "shared custody is unknown")

	// Reconcile order: legacy stores and unauthorized callers.
	legacy := policy.Reconcile_Facts{format = .Legacy_V1, authorized = true, revision_ok = true, sink_ok = true, phase = .Uncertain, known = true}
	expect(&v, policy.reconcile_decide(.Retry, legacy) == .Unsupported, "legacy store refuses reconciliation")
	legacy.authorized = false
	expect(&v, policy.reconcile_decide(.Retry, legacy) == .Refuse, "authority is checked before the format")
	bound := policy.Reconcile_Facts{
		format = .Bound_V2, authorized = true, revision_ok = true, sink_ok = true, phase = .Uncertain,
		evidence = .Missing, known = true, zero_effects = true,
	}
	expect(&v, policy.reconcile_decide(.Retry, bound) == .Grant_Retry, "verified absence with zero effects grants")
	bound.evidence = .Verified
	expect(&v, policy.reconcile_decide(.Retry, bound) == .Remain_Uncertain, "exact evidence is never retried")
	expect(&v, policy.reconcile_decide(.Quarantine, bound) == .Remain_Uncertain, "exact evidence is not sealed")
	bound.evidence = .Mismatch
	expect(&v, policy.reconcile_decide(.Retry, bound) == .Remain_Uncertain, "a mismatch is never retried")
	expect(&v, policy.reconcile_decide(.Quarantine, bound) == .Seal_Quarantine, "a mismatch is sealed")

	// Binding syntax and limits.
	good_text := [?]string{"alpha=local-sink-1,skip", "b.c_d-9=local-sink-2,queue"}
	for text in good_text {
		_, parsed := policy.parse_binding(text)
		expect(&v, parsed, text)
	}
	bad_text := [?]string{
		"", "alpha", "alpha=local-sink-1", "alpha=local-sink-1,", "alpha=,skip", "=local-sink-1,skip",
		"alpha=local-sink-3,skip", "alpha=local-sink-1,drop", "alpha=local-sink-1,skip,extra",
		"alpha beta=local-sink-1,skip", "-alpha=local-sink-1,skip", "alpha=Local-Sink-1,skip", "alpha=local-sink-1,Skip",
		"alpha=local-sink-1/../x,skip",
	}
	for text in bad_text {
		_, parsed := policy.parse_binding(text)
		expect(&v, !parsed, text)
	}
	list: [17]policy.Binding
	for i in 0 ..< 17 {
		list[i] = policy.Binding{source = ID_LIST[i], sink = .Local_Sink_1, mode = .Skip}
	}
	expect(&v, !policy.bindings_valid(list[:0]), "an empty binding list is refused")
	expect(&v, policy.bindings_valid(list[:1]), "one binding is valid")
	expect(&v, policy.bindings_valid(list[:policy.BINDINGS_MAX]), "the maximum binding list is valid")
	expect(&v, !policy.bindings_valid(list[:policy.BINDINGS_MAX + 1]), "one binding over the maximum is refused")
	dup := [2]policy.Binding{list[0], list[0]}
	expect(&v, !policy.bindings_valid(dup[:]), "duplicate sources are refused")

	// Sinks are a closed set with distinct private directories.
	for first in policy.SINKS {
		parsed, ok_sink := policy.parse_sink(policy.sink_name(first))
		expect(&v, ok_sink && parsed == first, "sink names round trip")
		dir := policy.sink_dir(first)
		expect(&v, len(dir) > 0, "sink directory is not empty")
		for i in 0 ..< len(dir) {
			expect(&v, dir[i] != '/' && dir[i] != '.', "sink directory is one plain path component")
		}
		for second in policy.SINKS {
			if first != second {
				expect(&v, policy.sink_dir(first) != policy.sink_dir(second), "sink directories are distinct")
			}
		}
	}
	_, ok_other := policy.parse_sink("local-sink-3")
	expect(&v, !ok_other, "an unknown sink is refused")
	return v.failed == 0
}

main :: proc() {
	if !vectors() {
		fmt.eprintln("boundary vectors failed")
		os.exit(1)
	}
	driver := q.Driver(State, Expected, Action){
		name            = "reconcile",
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
