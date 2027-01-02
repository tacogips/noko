// Replays Quint traces of odin/pkgregistry/removal.qnt through the production
// plan_removal. Only action inputs drive it. REMOVAL_MUTANT=url ignores the URL
// filter and must be rejected by the clean traces.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import reg "../../../odin/pkgregistry"
import q "../../../vendor/raven/quint-odin"

MUTANT :: #config(REMOVAL_MUTANT, "")

Action :: struct {
	op:              string,
	id, url:         int,
	has_url, check:  bool,
}

MAX_ROWS :: 8

Rows :: struct {
	codes: [MAX_ROWS]int,
	count: int,
}

Expected :: struct {
	rows, prior: Rows,
	outcome:     string,
}

Replay_State :: struct {
	rows, prior: Rows,
	outcome:     string,
	started:     bool,
}

steps, runs: int

num :: proc(r: q.Record, field: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), int)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_rows :: proc(r: q.Record, field: string) -> (out: Rows, err: q.Decode_Error) {
	items := q.expect_list(q.field_value(r, field)) or_return
	for item in items {
		if out.count == MAX_ROWS {break}
		out.codes[out.count] = q.expect_int(item, int) or_return
		out.count += 1
	}
	return out, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"rows", "inp", "res"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "id", "url", "hasUrl", "check"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.id = num(r, "id") or_return
	v.url = num(r, "url") or_return
	v.has_url = flag(r, "hasUrl") or_return
	v.check = flag(r, "check") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	e.rows = decode_rows(row, "rows") or_return
	out := q.expect_record(q.field_value(row, "res")) or_return
	q.require_exact_fields(out, {"outcome", "prior"}) or_return
	e.outcome = q.expect_string(q.field_value(out, "outcome")) or_return
	e.prior = decode_rows(out, "prior") or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init_state" {return false}
	runs += 1
	s^ = {outcome = "None", started = true}
	s.rows = {codes = {0 = 11, 1 = 22, 2 = 33}, count = 3}
	s.prior = s.rows
	return true
}

outcome_name :: proc(o: reg.Removal) -> string {
	switch o {
	case .Exhausted: return "Exhausted"
	case .Missing: return "Missing"
	case .Checked: return "Checked"
	case .Commit: return "Commit"
	}
	return "Other"
}

// The model code id * 10 + url as a configuration row.
row_of :: proc(code: int) -> reg.Row {
	return {id = fmt.tprintf("%d", code / 10), url = fmt.tprintf("%d", code % 10)}
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started || a.op != "remove" {return false}
	steps += 1
	rows: [MAX_ROWS]reg.Row
	for i in 0 ..< s.rows.count {rows[i] = row_of(s.rows.codes[i])}
	has_url := a.has_url
	when MUTANT == "url" {has_url = false}
	kept, outcome := reg.plan_removal(
		rows[:s.rows.count], fmt.tprintf("%d", a.id), fmt.tprintf("%d", a.url), has_url, a.check, context.temp_allocator,
	)
	s.prior = s.rows
	s.outcome = outcome_name(outcome)
	if outcome == .Commit {
		next: Rows
		for row in kept {
			for i in 0 ..< s.prior.count {
				if row_of(s.prior.codes[i]) == row {
					next.codes[next.count] = s.prior.codes[i]
					next.count += 1
					break
				}
			}
		}
		s.rows = next
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "outcome", e.outcome, s.outcome)
	ok = q.check_field(diffs, "rows", e.rows, s.rows) && ok
	ok = q.check_field(diffs, "prior", e.prior, s.prior) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name = "removal", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {
		fmt.eprintln("no replayed steps")
		os.exit(1)
	}
}
