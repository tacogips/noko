// Replays Quint traces of odin/pkgview/publish.qnt through the production
// decide_publish. Only action inputs drive it. PUB_MUTANT=stale bypasses the
// generation comparison and must be rejected by the clean traces.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import view "../../../odin/pkgview"
import q "../../../vendor/raven/quint-odin"

MUTANT :: #config(PUB_MUTANT, "")

Action :: struct {
	op, kind:                             string,
	check, overwrite, flushed, identical: bool,
}

Expected :: struct {
	source, captured, dest, expected_dest, value, writes, prior: int,
	staged, cancelled:                                           bool,
	outcome, reason:                                             string,
}

Replay_State :: struct {
	source, captured, dest, expected_dest, value, writes, prior: int,
	staged, cancelled, started:                                  bool,
	outcome, reason:                                             string,
}

steps, runs: int

num :: proc(r: q.Record, field: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), int)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "res"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "kind", "check", "overwrite", "flushed", "identical"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.kind = q.expect_string(q.field_value(r, "kind")) or_return
	v.check = flag(r, "check") or_return
	v.overwrite = flag(r, "overwrite") or_return
	v.flushed = flag(r, "flushed") or_return
	v.identical = flag(r, "identical") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"source", "captured", "dest", "expected", "staged", "cancelled", "value", "writes"}) or_return
	e.source = num(r, "source") or_return
	e.captured = num(r, "captured") or_return
	e.dest = num(r, "dest") or_return
	e.expected_dest = num(r, "expected") or_return
	e.staged = flag(r, "staged") or_return
	e.cancelled = flag(r, "cancelled") or_return
	e.value = num(r, "value") or_return
	e.writes = num(r, "writes") or_return
	out := q.expect_record(q.field_value(row, "res")) or_return
	q.require_exact_fields(out, {"outcome", "reason", "prior"}) or_return
	e.outcome = q.expect_string(q.field_value(out, "outcome")) or_return
	e.reason = q.expect_string(q.field_value(out, "reason")) or_return
	e.prior = num(out, "prior") or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init_state" {return false}
	runs += 1
	s^ = {}
	s.source = 1
	s.outcome, s.reason = "None", "None"
	s.started = true
	return true
}

outcome_name :: proc(o: view.Publish_Outcome) -> string {
	switch o {
	case .Refused: return "Refused"
	case .Checked: return "Checked"
	case .Unchanged: return "Unchanged"
	case .Committed: return "Committed"
	}
	return "Other"
}

reason_name :: proc(r: view.Publish_Reason) -> string {
	switch r {
	case .None: return "None"
	case .Cancelled: return "Cancelled"
	case .Invalid: return "Invalid"
	case .Stale_Inputs: return "Stale_Inputs"
	case .Stale_Destination: return "Stale_Destination"
	case .Stale_Index: return "Stale_Index"
	case .Exists: return "Exists"
	case .Not_Staged: return "Not_Staged"
	case .Not_Flushed: return "Not_Flushed"
	}
	return "Other"
}

kind_of :: proc(name: string) -> (view.Write_Kind, bool) {
	switch name {
	case "pack": return .Pack, true
	case "add": return .Add, true
	case "indexDefault": return .Index_Default, true
	case "indexFile": return .Index_File, true
	}
	return .Pack, false
}

generation :: proc(n: int) -> string {
	if n == 0 {return ""}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "g%d", n)
	return strings.to_string(b)
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	s.prior = s.value
	s.outcome, s.reason = "None", "None"
	switch a.op {
	case "capture":
		s.captured, s.expected_dest = s.source, s.dest
		s.staged, s.cancelled = false, false
	case "stage": s.staged = true
	case "mutate": s.source += 1
	case "race": s.dest += 1
	case "cancel": s.cancelled = true
	case "commit":
		kind, known := kind_of(a.kind)
		if !known {return false}
		current := s.source
		when MUTANT == "stale" {current = s.captured}
		outcome, reason := view.decide_publish(
			{
				kind = kind,
				check = a.check,
				valid = s.captured != 0,
				cancelled = s.cancelled,
				overwrite = a.overwrite,
				staged = s.staged,
				flushed = a.flushed,
				identical = a.identical,
				captured = generation(s.captured),
				current = generation(current),
				expected_destination = generation(s.expected_dest),
				destination = generation(s.dest),
			},
		)
		if outcome == .Committed {
			s.value = s.captured
			s.dest += 1
			s.writes += 1
		}
		s.outcome, s.reason = outcome_name(outcome), reason_name(reason)
		s.captured, s.staged, s.cancelled = 0, false, false
	case: return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "prior", e.prior, s.prior) && ok
	ok = q.check_field(diffs, "value", e.value, s.value) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "source", e.source, s.source) && ok
	ok = q.check_field(diffs, "captured", e.captured, s.captured) && ok
	ok = q.check_field(diffs, "dest", e.dest, s.dest) && ok
	ok = q.check_field(diffs, "expected", e.expected_dest, s.expected_dest) && ok
	ok = q.check_field(diffs, "staged", e.staged, s.staged) && ok
	ok = q.check_field(diffs, "cancelled", e.cancelled, s.cancelled) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name = "publish", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {
		fmt.eprintln("no replayed steps")
		os.exit(1)
	}
}
