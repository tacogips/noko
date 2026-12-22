package main

// ITF replay runner for odin/occurrence/occurrence.qnt.
//
// Trace text is untrusted data. Every operation name is decoded to an enum and
// every integer is range-checked against the model alphabet, so an unknown name
// or an out-of-range value is a decode fault with a fixed message.
//
// The runner rebuilds each state from the recorded inputs alone. For every tick
// it builds a real observation, runs the production calendar search, policy
// resolution and overlap admission (occurrence.evaluate), encodes the real
// payload bytes, and runs the production ledger decision
// (occurrence.ledger_decide). Source, row and token bookkeeping is mirrored
// from the design text. Expected fields are decoded on their own, compared and
// never written into the state. After every step the runner compares the
// decision, the effect, both cursors, both source owners, every slot, the next
// token and the projected counts.
//
// Targeted mutants build this runner with -define:OCCURRENCE_MUTANT=NAME. Each
// swaps one production decision for a defective one in mutant.odin, and
// replaying a correct trace through it must diverge.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import occurrence ".."

STATE_VARS := [?]string{"inp", "st", "acc"}
INP_FIELDS := [?]string{"op", "src", "day", "pos", "mode", "active", "queued", "pol"}
ST_FIELDS := [?]string{"c0", "c1", "own0", "own1", "a1", "a2", "a3", "b1", "b2", "b3", "nextTok", "pa", "pq", "res", "eff"}
SLOT_FIELDS := [?]string{"day", "ph", "tok", "pl"}
SLOT_NAMES := [?]string{"a1", "a2", "a3", "b1", "b2", "b3"}
POLICY_NAMES := [?]string{"skip", "cancelRunning", "queue", "concurrent"}
ROUTINES := [?]string{"r0", "r1"}

// 2024-01-01T00:00:00Z. Tick d is the midnight d days later.
BASE :: i64(1704067200)
DAY_SECONDS :: i64(86400)

Op :: enum u8 {
	Init, Tick, Ack, Ordinary, Crash,
}

Action :: struct {
	op:                              Op,
	src, day, pos, mode:             int,
	active, queued, pol:             int,
}

Slot :: struct {
	day, ph, tok, pl: int,
}

Obs :: struct {
	cursor, own:    [2]int,
	slots:          [2][3]Slot,
	next_tok:       int,
	pa, pq:         int,
	res, eff:       string,
}

State :: struct {
	obs:      Obs,
	accepted: bool,
	payload:  [2][3][occurrence.PAYLOAD_LIMIT]u8,
	plen:     [2][3]int,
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
	case "tick": return .Tick, true
	case "ack": return .Ack, true
	case "ordinary": return .Ordinary, true
	case "crash": return .Crash, true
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
	out.src, err = ranged(q.field_value(inp, "src"), 0, 1, "src outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "src")}
	out.day, err = ranged(q.field_value(inp, "day"), 0, 4, "day outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "day")}
	out.pos, err = ranged(q.field_value(inp, "pos"), 0, 3, "pos outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "pos")}
	out.mode, err = ranged(q.field_value(inp, "mode"), 0, 3, "mode outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "mode")}
	out.active, err = ranged(q.field_value(inp, "active"), 0, 2, "active outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "active")}
	out.queued, err = ranged(q.field_value(inp, "queued"), 0, 1, "queued outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "queued")}
	out.pol, err = ranged(q.field_value(inp, "pol"), 0, 3, "pol outside the model alphabet")
	if err != nil {return {}, q.in_field(err, "pol")}
	if op == .Tick && (out.day < 1 || out.pos < 1) {return {}, fault("tick input outside its alphabet")}
	return out, nil
}

decode_slot :: proc(v: q.Value) -> (s: Slot, err: q.Decode_Error) {
	rec := q.expect_record(v) or_return
	q.require_exact_fields(rec, SLOT_FIELDS[:]) or_return
	s.day = ranged(q.field_value(rec, "day"), 0, 4, "slot day outside the model alphabet") or_return
	s.ph = ranged(q.field_value(rec, "ph"), 0, 3, "slot phase outside the model alphabet") or_return
	s.tok = ranged(q.field_value(rec, "tok"), 0, 1000, "slot token outside the model alphabet") or_return
	s.pl = ranged(q.field_value(rec, "pl"), 0, 1000, "slot payload outside the model alphabet") or_return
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
	o.own[0] = ranged(q.field_value(st, "own0"), 0, 2, "own0 outside the model alphabet") or_return
	o.own[1] = ranged(q.field_value(st, "own1"), 0, 2, "own1 outside the model alphabet") or_return
	for name, i in SLOT_NAMES {
		o.slots[i / 3][i % 3] = decode_slot(q.field_value(st, name)) or_return
	}
	o.next_tok = ranged(q.field_value(st, "nextTok"), 1, 1000, "nextTok outside the model alphabet") or_return
	o.pa = ranged(q.field_value(st, "pa"), 0, 1000, "pa outside the model alphabet") or_return
	o.pq = ranged(q.field_value(st, "pq"), 0, 1000, "pq outside the model alphabet") or_return
	o.res = q.expect_string(q.field_value(st, "res")) or_return
	o.eff = q.expect_string(q.field_value(st, "eff")) or_return
	return
}

initial :: proc() -> Obs {
	return Obs{next_tok = 1, res = "init", eff = "none"}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s^ = {}
	s.obs = initial()
	s.accepted = true
	return true
}

done :: proc(s: ^State, res, eff: string, ok: bool) {
	s.obs.res, s.obs.eff = res, eff
	s.accepted = ok
}

find_day :: proc(o: ^Obs, src, day: int) -> int {
	for p in 1 ..= 3 {
		if o.slots[src][p - 1].day == day {return p}
	}
	return 0
}

open_count :: proc(o: ^Obs, src: int) -> int {
	n := 0
	for p in 0 ..< 3 {
		if o.slots[src][p].day != 0 && o.slots[src][p].ph < 3 {n += 1}
	}
	return n
}

last_row :: proc(o: ^Obs, src: int) -> (day: int, found: bool) {
	for p := 2; p >= 0; p -= 1 {
		if o.slots[src][p].day != 0 {return o.slots[src][p].day, true}
	}
	return 0, false
}

tick_second :: proc(day: int) -> i64 {
	return BASE + i64(day) * DAY_SECONDS
}

// Observation of one tick. Mode 0 is one second after midnight, mode 1 two
// hours after, mode 2 uses an impossible rule and mode 3 is exactly midnight.
tick_input :: proc(a: Action) -> occurrence.Input {
	expr := "0 0 0 * * *"
	if a.mode == 2 {expr = "0 0 0 31 2 *"}
	secs := tick_second(a.day)
	switch a.mode {
	case 0, 2: secs += 1
	case 1: secs += 7200
	}
	return occurrence.Input {
		routine = ROUTINES[a.src], zone_id = "UTC", expr = expr, observed = occurrence.Instant{secs = secs},
		binding = occurrence.Layer{policy = POLICY_NAMES[a.pol]}, counts = occurrence.Counts{active = u32(a.active), queued = u32(a.queued)},
	}
}

ledger_slug :: proc(v: occurrence.Ledger_Verdict) -> string {
	switch v {
	case .Accept: return "accept"
	case .Duplicate: return "duplicate"
	case .Conflict: return "conflict"
	case .Skipped: return "skipped"
	case .Full: return "full"
	case .Overlap: return "overlap"
	case .Gap: return "gap"
	case .Exhausted: return "exhausted"
	case .Rollback: return "rollback"
	case .Invalid: return "invalid"
	}
	return "invalid"
}

step_tick :: proc(s: ^State, a: Action) {
	o := &s.obs
	in_ := tick_input(a)
	ev, err := evaluate_input(in_)
	if err != .None {
		done(s, "invalid", "none", false)
		return
	}
	switch ev.outcome {
	case .No_Match:
		o.pa, o.pq = 0, 0
		done(s, "no_match", "none", true)
		return
	case .Stale:
		o.pa, o.pq = 0, 0
		done(s, "stale", "none", true)
		return
	case .Eligible:
	}
	o.pa, o.pq = int(ev.projected.active), int(ev.projected.queued)
	bytes: [occurrence.PAYLOAD_LIMIT]u8
	n, ok := occurrence.payload_encode(
		bytes[:],
		occurrence.Payload_Fields {
			routine = in_.routine, zone_id = in_.zone_id, schedule = ev.schedule, selected = ev.selected,
			resolved = ev.resolved, counts = in_.counts, decision = ev.decision, projected = ev.projected,
		},
	)
	if !ok {
		done(s, "invalid", "none", false)
		return
	}
	pl := a.pol * 100 + a.active * 10 + a.queued
	found := find_day(o, a.src, a.day)
	facts := occurrence.Ledger_Facts {
		foreign_source = o.own[a.src] == 2,
		key_found      = found != 0,
		position_held  = o.slots[a.src][a.pos - 1].day != 0,
		unsettled      = open_count(o, a.src) > 0,
		cursor         = i64(o.cursor[a.src]),
	}
	if found != 0 {
		facts.key_same = found == a.pos && string(s.payload[a.src][found - 1][:s.plen[a.src][found - 1]]) == string(bytes[:n])
	}
	if last, has := last_row(o, a.src); has {
		facts.has_last, facts.last = true, tick_second(last)
	}
	verdict := decide_ledger(i64(a.pos), ev.decision, ev.selected, facts)
	if verdict != .Accept {
		done(s, ledger_slug(verdict), "none", verdict == .Duplicate || verdict == .Skipped)
		return
	}
	o.slots[a.src][a.pos - 1] = Slot{day = a.day, tok = o.next_tok, pl = pl}
	copy(s.payload[a.src][a.pos - 1][:], bytes[:n])
	s.plen[a.src][a.pos - 1] = n
	o.next_tok += 1
	o.own[a.src] = 1
	o.cursor[a.src] = cursor_after_accept(o.cursor[a.src], a.pos)
	done(s, "accept", "insert", true)
}

step_ack :: proc(s: ^State, a: Action) {
	o := &s.obs
	p := o.cursor[a.src] + 1
	if p > 3 || o.slots[a.src][p - 1].day == 0 || o.slots[a.src][p - 1].ph == 3 {
		done(s, "idle", "none", false)
		return
	}
	o.slots[a.src][p - 1].ph = 3
	o.cursor[a.src] = p
	done(s, "confirm", "confirm", true)
}

step_ordinary :: proc(s: ^State, a: Action) {
	o := &s.obs
	switch o.own[a.src] {
	case 1: done(s, "conflict", "none", false)
	case 0:
		o.own[a.src] = 2
		done(s, "accept", "ordinary", true)
	case: done(s, "accept", "none", true)
	}
}

step_crash :: proc(s: ^State, a: Action) {
	done(s, "crash", "none", true)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init: return false
	case .Tick: step_tick(s, a)
	case .Ack: step_ack(s, a)
	case .Ordinary: step_ordinary(s, a)
	case .Crash: step_crash(s, a)
	}
	return true
}

slot_text :: proc(x: Slot) -> string {
	return fmt.tprintf("day=%d ph=%d tok=%d pl=%d", x.day, x.ph, x.tok, x.pl)
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "acc", want.accepted, s.accepted)
	ok = q.check_field(diffs, "res", e.res, a.res) && ok
	ok = q.check_field(diffs, "eff", e.eff, a.eff) && ok
	ok = q.check_field(diffs, "c0", e.cursor[0], a.cursor[0]) && ok
	ok = q.check_field(diffs, "c1", e.cursor[1], a.cursor[1]) && ok
	ok = q.check_field(diffs, "own0", e.own[0], a.own[0]) && ok
	ok = q.check_field(diffs, "own1", e.own[1], a.own[1]) && ok
	for name, i in SLOT_NAMES {
		ok = q.check_field(diffs, name, slot_text(e.slots[i / 3][i % 3]), slot_text(a.slots[i / 3][i % 3])) && ok
	}
	ok = q.check_field(diffs, "nextTok", e.next_tok, a.next_tok) && ok
	ok = q.check_field(diffs, "pa", e.pa, a.pa) && ok
	ok = q.check_field(diffs, "pq", e.pq, a.pq) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	switch action.op {
	case .Init: return "init"
	case .Tick: return "tick"
	case .Ack: return "ack"
	case .Ordinary: return "ordinary"
	case .Crash: return "crash"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name            = "occurrence",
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
