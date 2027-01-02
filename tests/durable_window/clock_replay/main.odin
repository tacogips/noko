package main

// Production ITF replay of tests/durable_window/clock.qnt through the public
// runstate.decide_priority. Each row gives one boundary sample in `inp` and the
// model's independent `priority`. The initial row is compared like every other.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import rs "../../../odin/runstate"

START :: 10
DURATION :: 1000
LAST :: 100

STATE_VARS := [?]string{"inp", "priority"}
INP_FIELDS := [?]string{"now", "cancel", "lost", "recovering", "dispatched"}

Action :: struct {
	now:                                i64,
	cancel, lost, recovering, dispatched: bool,
}

Expected :: struct {
	priority: string,
}

State :: struct {
	priority: string,
}

steps: int

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.now = q.expect_int(q.field_value(inp, "now"), i64) or_return
	if act.now < 0 {
		return {}, q.Decode_Fault{.Type_Mismatch, "negative instant", 0}
	}
	act.cancel = q.expect_bool(q.field_value(inp, "cancel")) or_return
	act.lost = q.expect_bool(q.field_value(inp, "lost")) or_return
	act.recovering = q.expect_bool(q.field_value(inp, "recovering")) or_return
	act.dispatched = q.expect_bool(q.field_value(inp, "dispatched")) or_return
	return act, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.priority = q.expect_string(q.field_value(row, "priority")) or_return
	return e, nil
}

evaluate :: proc(s: ^State, a: Action) -> bool {
	header := rs.Header{start_ms = START, deadline_ms = DURATION}
	entries := [1]rs.Active{{phase = .Dispatched}}
	held := entries[:1] if a.dispatched else entries[:0]
	got := rs.decide_priority(header, LAST, held, {now_ms = u64(a.now), cancel = a.cancel}, a.lost, a.recovering)
	s.priority = fmt.tprintf("%v", got.priority)
	steps += 1
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	return q.check_field(diffs, "priority", e.priority, s.priority)
}

action_name :: proc(a: Action) -> string {
	return "sample"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "clock",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = evaluate,
		apply_step      = evaluate,
		compare         = compare,
		action_name     = action_name,
	}
	if code := q.run_cli(driver); code != 0 {
		os.exit(code)
	}
	if steps == 0 {
		os.exit(1)
	}
}
