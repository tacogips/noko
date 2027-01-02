package main

// ITF replay runner for odin/eventschedules/schedules.qnt. Each state is
// rebuilt from the recorded inputs alone through the production selection,
// row, cancel, validation, admission, snapshot and commit decisions. Expected
// fields are decoded separately, compared and never written into the state.
// Trace text is untrusted data with range checked integers.

import "core:os"
import q "../../../vendor/raven/quint-odin"
import es ".."

STATE_VARS := [?]string{"inp", "st"}
INP_FIELDS := [?]string{"op", "id", "arg"}
ST_FIELDS := [?]string{"pa", "pb", "rev", "valid", "owned", "held", "snap", "tgt", "durable", "res", "rows", "marks", "probe"}
IDS := [?]string{"", "a", "w", "b", "missing"}

Op :: enum u8 {
	Init, List, Inspect, Begin, Commit, Edit, Break, Repair, Horizon, Day, Boundary,
}

OP_NAMES := [Op]string {
	.Init = "init", .List = "list", .Inspect = "inspect", .Begin = "begin", .Commit = "commit", .Edit = "edit",
	.Break = "break", .Repair = "repair", .Horizon = "horizon", .Day = "day", .Boundary = "boundary",
}

Action :: struct {
	op:      Op,
	id, arg: int,
}

Obs :: struct {
	pa, pb, valid, owned, held, durable: bool,
	rev, snap, tgt, rows, marks, probe:  int,
	res:                                 string,
}

State :: struct {
	obs: Obs,
}

Expected :: struct {
	obs: Obs,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

decode_action :: proc(row: q.Record, a := context.allocator) -> (out: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	name := q.expect_string(q.field_value(inp, "op")) or_return
	known := false
	for each in Op {
		if OP_NAMES[each] == name {
			out.op, known = each, true
		}
	}
	if !known {return {}, fault("unknown op")}
	out.id = ranged(q.field_value(inp, "id"), 0, 4, "id outside the model alphabet") or_return
	out.arg = ranged(q.field_value(inp, "arg"), 0, 15, "arg outside the model alphabet") or_return
	return
}

decode_expected :: proc(row: q.Record, a := context.allocator) -> (out: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "st")) or_return
	q.require_exact_fields(st, ST_FIELDS[:]) or_return
	o := &out.obs
	o.pa = q.expect_bool(q.field_value(st, "pa")) or_return
	o.pb = q.expect_bool(q.field_value(st, "pb")) or_return
	o.valid = q.expect_bool(q.field_value(st, "valid")) or_return
	o.owned = q.expect_bool(q.field_value(st, "owned")) or_return
	o.held = q.expect_bool(q.field_value(st, "held")) or_return
	o.durable = q.expect_bool(q.field_value(st, "durable")) or_return
	o.rev = ranged(q.field_value(st, "rev"), 0, 1000, "rev outside the model alphabet") or_return
	o.snap = ranged(q.field_value(st, "snap"), 0, 1000, "snap outside the model alphabet") or_return
	o.tgt = ranged(q.field_value(st, "tgt"), 0, 4, "tgt outside the model alphabet") or_return
	o.rows = ranged(q.field_value(st, "rows"), 0, 99, "rows outside the model alphabet") or_return
	o.marks = ranged(q.field_value(st, "marks"), 0, 99, "marks outside the model alphabet") or_return
	o.probe = ranged(q.field_value(st, "probe"), 0, 1000, "probe outside the model alphabet") or_return
	o.res = q.expect_string(q.field_value(st, "res")) or_return
	return
}

initial :: proc() -> Obs {
	return Obs{valid = true, owned = true, durable = true, res = "init"}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Init {return false}
	s.obs = initial()
	return true
}

reply :: proc(o: ^Obs, res: string) {
	o.res, o.rows, o.marks, o.probe = res, 0, 0, 0
}

// The modelled file as typed sources. An invalid document repeats an id.
sources_of :: proc(o: ^Obs) -> [3]es.Source {
	return {
		{kind = .Cron, id = "a", schedule = "0 * * * * *", paused = o.pa},
		{kind = .Webhook, id = "w" if o.valid else "a"},
		{kind = .Cron, id = "b", schedule = "0 0 * * * *", paused = o.pb},
	}
}

read_gate :: proc(o: ^Obs, sources: []es.Source) -> string {
	root := es.File_Meta{is_dir = true, owner = 501 if o.owned else 502, caller = 501, mode = 0o700, links = 2}
	if !es.root_admitted(root) {
		return "unsafe"
	}
	cfg := es.Config{sources = sources}
	buf: [512]u8
	report := es.Report{buf = buf[:]}
	return "ok" if es.validate(&cfg, "/fixture", &report) else "invalid"
}

// Appends the production rows of a listing or a lookup to the observation.
show :: proc(o: ^Obs, sources: []es.Source, id: string, has_id: bool) {
	o.res, o.rows, o.marks, o.probe = "ok", 0, 0, 0
	for k in 0 ..< len(sources) {
		i := row_position(k, len(sources))
		if !es.selected(sources[i], id, has_id) {
			continue
		}
		row, ok := es.row_of(sources[i], 0)
		digit := 3
		if ok && row.paused && !row.has_next {
			digit = 2
		} else if ok && !row.paused && row.has_next {
			digit = 1
		}
		o.rows = o.rows * 10 + i + 1
		o.marks = o.marks * 10 + digit
	}
}

step_begin :: proc(o: ^Obs, a: Action) {
	sources := sources_of(o)
	gate := read_gate(o, sources[:])
	if gate == "unsafe" || (!o.held && gate != "ok") {
		reply(o, gate)
		return
	}
	if o.held {
		reply(o, "busy")
		return
	}
	id := mapped_id(IDS[a.id])
	decision, target := es.cancel_decide(sources[:], id)
	switch decision {
	case .Not_Found:
		reply(o, "not_found")
	case .Already_Paused:
		o.durable = directory_outcome(a.arg != 2) == .Durable
		if o.durable {
			show(o, sources[:], id, true)
		} else {
			reply(o, "unknown")
		}
	case .Pause:
		reply(o, "staged")
		o.held, o.snap, o.tgt = true, o.rev, target + 1
	}
}

step_commit :: proc(o: ^Obs, a: Action) -> bool {
	if !o.held {return false}
	o.held = false
	if a.arg == 1 {
		reply(o, "write_failed")
		return true
	}
	if !current_snapshot(o.owned, o.snap == o.rev) {
		reply(o, "stale")
		return true
	}
	before := sources_of(o)
	// An accepted stale commit can see an invalid file. Targets stay in range.
	index := o.tgt - 1
	if index == 0 {
		o.pa = true
	} else {
		o.pb = true
	}
	o.rev += 1
	after := sources_of(o)
	if !es.only_pause_changed(before[:], after[:], index) {
		reply(o, "changed_too_much")
		return true
	}
	switch directory_outcome(a.arg != 2) {
	case .Durable:
		o.durable = true
		show(o, after[:], before[index].id, true)
	case .Durability_Unknown:
		o.durable = false
		reply(o, "unknown")
	case .Refused:
		reply(o, "write_failed")
	}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	o := &s.obs
	switch a.op {
	case .Init:
		return false
	case .List, .Inspect:
		sources := sources_of(o)
		gate := read_gate(o, sources[:])
		if gate != "ok" {
			reply(o, gate)
			break
		}
		if a.op == .List {
			show(o, sources[:], "", false)
			break
		}
		id := mapped_id(IDS[a.id])
		if _, found := es.cron_index(sources[:], id); !found {
			reply(o, "not_found")
			break
		}
		show(o, sources[:], id, true)
	case .Begin:
		step_begin(o, a)
	case .Commit:
		return step_commit(o, a)
	case .Edit:
		reply(o, "edited")
		o.rev += 1
	case .Break:
		reply(o, "broken")
		if a.arg == 1 {
			o.valid = false
			o.rev += 1
		} else {
			o.owned = false
		}
	case .Repair:
		reply(o, "repaired")
		if !o.valid {
			o.rev += 1
		}
		o.valid, o.owned = true, true
	case .Horizon:
		distances := [4]i64{0, 1, es.HORIZON, es.HORIZON + 1}
		reply(o, "probe")
		if a.arg > 3 {return false}
		o.probe = 1 if horizon_holds(1000, 1000 + distances[a.arg]) else 0
	case .Day:
		reply(o, "probe")
		o.probe = 1 if day_holds(a.arg & 8 != 0, a.arg & 4 != 0, a.arg & 2 != 0, a.arg & 1 != 0) else 0
	case .Boundary:
		schedule, ok := es.parse("0 * * * * *")
		if !ok {return false}
		second, found, representable := following_second(schedule, 59 + i64(a.arg))
		reply(o, "probe")
		if found && representable {
			o.probe = int(second)
		}
	}
	return true
}

compare :: proc(s: ^State, expected: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	want := expected
	a, e := &s.obs, &want.obs
	ok := q.check_field(diffs, "res", e.res, a.res)
	ok = q.check_field(diffs, "rows", e.rows, a.rows) && ok
	ok = q.check_field(diffs, "marks", e.marks, a.marks) && ok
	ok = q.check_field(diffs, "probe", e.probe, a.probe) && ok
	ok = q.check_field(diffs, "pa", e.pa, a.pa) && ok
	ok = q.check_field(diffs, "pb", e.pb, a.pb) && ok
	ok = q.check_field(diffs, "rev", e.rev, a.rev) && ok
	ok = q.check_field(diffs, "valid", e.valid, a.valid) && ok
	ok = q.check_field(diffs, "owned", e.owned, a.owned) && ok
	ok = q.check_field(diffs, "held", e.held, a.held) && ok
	ok = q.check_field(diffs, "snap", e.snap, a.snap) && ok
	ok = q.check_field(diffs, "tgt", e.tgt, a.tgt) && ok
	ok = q.check_field(diffs, "durable", e.durable, a.durable) && ok
	return ok
}

action_name :: proc(action: Action) -> string {
	return OP_NAMES[action.op]
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "schedules",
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
