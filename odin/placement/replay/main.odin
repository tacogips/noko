package main

// ITF replay for odin/placement/model.qnt (see the noko worker design note under docs/migration).
//
// This package imports only odin/placement and uses its public `step`,
// `invariant` and value types. Each trace row is decoded twice. The `inp`
// record gives the event and its inputs. The other variables give the expected
// observations. The event runs through the production `step` on a State that
// this runner owns. Observations are read only from that State and from the
// decision, effect and binding `step` returned. No expected value is copied
// into the actual state. The initial row is compared like every other row.
//
// Malformed traces, unknown operations, missing or surplus fields and
// out-of-alphabet integers are decode faults with fixed text.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import placement ".."

NJOBS :: 2
SLOTS :: placement.SLOTS

#assert(placement.SLOTS == 2)

STATE_VARS := [?]string{"st", "prev", "rep", "eff", "bnd", "inp"}
INP_FIELDS := [?]string{"op", "b", "now", "code", "digest", "n", "epoch"}
BD_FIELDS := [?]string{"idx", "slot", "epoch", "attempt", "gen", "deadline"}
JOB_FIELDS := [?]string{"phase", "b", "charged", "published", "code", "digest"}
ST_FIELDS := [?]string{"cancel", "epoch", "nextGen", "launches", "charges", "jobs", "owner"}
DECISIONS := [?]string {
	"Invalid", "Opened", "Epoch_Advanced", "Reserved", "Idle", "Accepted", "Fenced", "Authorized",
	"Refused_State", "Refused_Cancelled", "Refused_Late", "Refused_Limit", "Published", "Duplicate",
	"Conflict", "Rejected_Cancelled", "Rejected_Late", "Marked_Lost", "Stop_Freed", "Retry_Queued",
	"Cancelled_Job", "Exhausted_Job", "Cancel_Recorded", "Cancel_Repeat",
}
EFFECTS := [?]string{"None", "Launch", "Send_Go", "Send_Stop", "Ack"}
PHASES := [?]string{"queued", "reserved", "ready", "charged", "lost", "done", "cancelled", "exhausted"}

Action :: struct {
	name: string,
	ev:   placement.Event,
}

Exp_Job :: struct {
	phase:                       string,
	b:                           placement.Binding,
	charged, published:          i64,
	code, digest:                i64,
}

Expected :: struct {
	rep, eff:                                   string,
	bnd:                                        placement.Binding,
	cancel:                                     bool,
	epoch, next_gen, launches, charges:         i64,
	jobs:                                       [NJOBS]Exp_Job,
	owner:                                      [SLOTS]i64,
}

State :: struct {
	live: bool,
	s:    placement.State,
	rep:  string,
	eff:  string,
	bnd:  placement.Binding,
}

inits, steps: int

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

int_value :: proc(v: q.Value, lo, hi: i64) -> (x: i64, err: q.Decode_Error) {
	got, got_err := q.expect_int(v, i64)
	if got_err != nil {
		return 0, got_err
	}
	x = got
	if x < lo || x > hi {
		return 0, fault("outside the model alphabet")
	}
	return x, nil
}

ranged :: proc(r: q.Record, name: string, lo, hi: i64) -> (x: i64, err: q.Decode_Error) {
	x, err = int_value(q.field_value(r, name), lo, hi)
	if err != nil {
		return 0, q.in_field(err, name)
	}
	return x, nil
}

choice :: proc(v: q.Value, names: []string, detail: string) -> (s: string, err: q.Decode_Error) {
	got, got_err := q.expect_string(v)
	if got_err != nil {
		return "", got_err
	}
	for n in names {
		if n == got {
			return got, nil
		}
	}
	return "", fault(detail)
}

decode_bd :: proc(v: q.Value) -> (b: placement.Binding, err: q.Decode_Error) {
	r := q.expect_record(v) or_return
	q.require_exact_fields(r, BD_FIELDS[:]) or_return
	b.idx = u8(ranged(r, "idx", 0, 15) or_return)
	b.slot = u8(ranged(r, "slot", 0, 1) or_return)
	b.epoch = u32(ranged(r, "epoch", 0, 1000) or_return)
	b.attempt = u8(ranged(r, "attempt", 0, 20) or_return)
	b.gen = u32(ranged(r, "gen", 0, 1000) or_return)
	b.deadline = u64(ranged(r, "deadline", 0, 1000000) or_return)
	return b, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	name := q.expect_string(q.field_value(inp, "op")) or_return
	act.name = name
	switch name {
	case "init":      act.ev.kind = .Open
	case "schedule":  act.ev.kind = .Schedule
	case "ready":     act.ev.kind = .Ready
	case "authorize": act.ev.kind = .Authorize
	case "result":    act.ev.kind = .Result
	case "lost":      act.ev.kind = .Lost
	case "stopped":   act.ev.kind = .Stopped
	case "cancel":    act.ev.kind = .Cancel
	case "takeover":  act.ev.kind = .Takeover
	case:             return {}, fault("unknown op")
	}
	act.ev.b = decode_bd(q.field_value(inp, "b")) or_return
	act.ev.now = u64(ranged(inp, "now", 0, 100000) or_return)
	act.ev.code = u16(ranged(inp, "code", 0, 1000) or_return)
	act.ev.digest[0] = u8(ranged(inp, "digest", 0, 255) or_return)
	act.ev.n = u8(ranged(inp, "n", 0, placement.MAX_JOBS) or_return)
	act.ev.epoch = u32(ranged(inp, "epoch", 0, 1000) or_return)
	return act, nil
}

map_key :: proc(entry: q.Map_Entry, seen: []bool) -> (k: int, err: q.Decode_Error) {
	x := q.expect_int(entry.key, i64) or_return
	if x < 0 || int(x) >= len(seen) || seen[x] {
		return 0, fault("bad map key")
	}
	seen[x] = true
	return int(x), nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.rep = choice(q.field_value(row, "rep"), DECISIONS[:], "unknown decision") or_return
	e.eff = choice(q.field_value(row, "eff"), EFFECTS[:], "unknown effect") or_return
	e.bnd = decode_bd(q.field_value(row, "bnd")) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	e.cancel = q.expect_bool(q.field_value(st, "cancel")) or_return
	e.epoch = ranged(st, "epoch", 0, 1000) or_return
	e.next_gen = ranged(st, "nextGen", 0, 1000) or_return
	e.launches = ranged(st, "launches", 0, 100) or_return
	e.charges = ranged(st, "charges", 0, 100) or_return

	jobs := q.expect_map(q.field_value(st, "jobs")) or_return
	if len(jobs) != NJOBS {
		return e, fault("jobs need one entry per job")
	}
	seen_jobs: [NJOBS]bool
	for entry in jobs {
		k := map_key(entry, seen_jobs[:]) or_return
		rec := q.expect_record(entry.value) or_return
		q.require_exact_fields(rec, JOB_FIELDS[:]) or_return
		e.jobs[k].phase = choice(q.field_value(rec, "phase"), PHASES[:], "unknown phase") or_return
		e.jobs[k].b = decode_bd(q.field_value(rec, "b")) or_return
		e.jobs[k].charged = ranged(rec, "charged", 0, 100) or_return
		e.jobs[k].published = ranged(rec, "published", 0, 1) or_return
		e.jobs[k].code = ranged(rec, "code", 0, 1000) or_return
		e.jobs[k].digest = ranged(rec, "digest", 0, 255) or_return
	}
	owner := q.expect_map(q.field_value(st, "owner")) or_return
	if len(owner) != SLOTS {
		return e, fault("owner needs one entry per slot")
	}
	seen_owner: [SLOTS]bool
	for entry in owner {
		k := map_key(entry, seen_owner[:]) or_return
		e.owner[k] = int_value(entry.value, -1, NJOBS - 1) or_return
	}
	return e, nil
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.ev.kind != .Open || s.live {
		return false
	}
	s^ = State{live = true}
	d, eff, b := placement.step(&s.s, a.ev)
	s.rep, s.eff, s.bnd = fmt.tprintf("%v", d), fmt.tprintf("%v", eff), b
	inits += 1
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if !s.live || a.ev.kind == .Open {
		return false
	}
	d, eff, b := placement.step(&s.s, a.ev)
	s.rep, s.eff, s.bnd = fmt.tprintf("%v", d), fmt.tprintf("%v", eff), b
	steps += 1
	return true
}

phase_name :: proc(p: placement.Phase) -> string {
	switch p {
	case .Queued:    return "queued"
	case .Reserved:  return "reserved"
	case .Ready:     return "ready"
	case .Charged:   return "charged"
	case .Lost:      return "lost"
	case .Done:      return "done"
	case .Cancelled: return "cancelled"
	case .Exhausted: return "exhausted"
	}
	return "?"
}

bd_text :: proc(b: placement.Binding) -> string {
	return fmt.tprintf("%d.%d.%d.%d.%d.%d", b.idx, b.slot, b.epoch, b.attempt, b.gen, b.deadline)
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	w := &s.s
	ok := q.check_field(diffs, "reply", e.rep, s.rep)
	ok = q.check_field(diffs, "effect", e.eff, s.eff) && ok
	ok = q.check_field(diffs, "binding", bd_text(e.bnd), bd_text(s.bnd)) && ok
	ok = q.check_field(diffs, "cancel", e.cancel, w.cancel) && ok
	ok = q.check_field(diffs, "epoch", e.epoch, i64(w.epoch)) && ok
	ok = q.check_field(diffs, "nextGen", e.next_gen, i64(w.next_gen)) && ok
	ok = q.check_field(diffs, "launches", e.launches, i64(w.launches)) && ok
	ok = q.check_field(diffs, "charges", e.charges, i64(w.charges)) && ok
	for k in 0 ..< SLOTS {
		ok = q.check_field(diffs, fmt.tprintf("owner%d", k), e.owner[k], i64(w.owner[k])) && ok
	}
	for i in 0 ..< NJOBS {
		j := &w.jobs[i]
		ok = q.check_field(diffs, fmt.tprintf("job%d.phase", i), e.jobs[i].phase, phase_name(j.phase)) && ok
		ok = q.check_field(diffs, fmt.tprintf("job%d.binding", i), bd_text(e.jobs[i].b), bd_text(j.b)) && ok
		ok = q.check_field(diffs, fmt.tprintf("job%d.charged", i), e.jobs[i].charged, i64(j.charged)) && ok
		ok = q.check_field(diffs, fmt.tprintf("job%d.published", i), e.jobs[i].published, i64(j.published)) && ok
		ok = q.check_field(diffs, fmt.tprintf("job%d.code", i), e.jobs[i].code, i64(j.code)) && ok
		ok = q.check_field(diffs, fmt.tprintf("job%d.digest", i), e.jobs[i].digest, i64(j.digest[0])) && ok
	}
	ok = q.check_field(diffs, "invariant", true, placement.invariant(w)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.name
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "placement",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	if code := q.run_cli(driver); code != 0 {
		os.exit(code)
	}
	if inits == 0 || steps == 0 {
		os.exit(1)
	}
}
