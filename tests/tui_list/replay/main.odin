package main

// Replay of odin/tuicontrol/runs.qnt. Only the recorded inputs drive the public
// production procedures. The rows carry a payload that the decisions must never
// lose: field tags checks it. `read` is the caller's work and is done here.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import tc "../../../odin/tuicontrol"

LIMIT :: 1_000_000
ROWS :: 4

Row :: struct {
	using mark: tc.Run_Mark,
	tag:        int, // the number, set when the row first appears
}

Action :: struct {
	name:               string,
	init:               bool,
	fresh:              [ROWS]u64,
	fresh_n:            int,
	index, first, last: int,
	at:                 u64,
	cls:                tc.Run_Class,
}

Replay_State :: struct {
	core:   tc.Runs,
	rows:   [ROWS]Row,
	count:  int,
	answer: int, // -1 when the last operation had none
	flag:   bool,
	kept:   bool, // every row that stayed kept its payload
}

CLASSES := [tc.Run_Class]string{.Unread = "unread", .Moving = "moving", .Settled = "settled"}
OPS := [?]string{"init", "scan", "pick", "open", "back", "refresh", "poll", "choose", "read"}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

number :: proc(value: q.Value) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(value, i64) or_return
	if x < -1 || x > LIMIT {return 0, fault("number outside the model bounds")}
	return int(x), nil
}

class_of :: proc(value: q.Value) -> (out: tc.Run_Class, err: q.Decode_Error) {
	name := q.expect_string(value) or_return
	for candidate, class in CLASSES {
		if candidate == name {return class, nil}
	}
	return .Unread, fault("unknown class")
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	op := q.expect_string(q.field_value(inp, "op")) or_return
	for name in OPS {
		if name == op {out.name = name}
	}
	if out.name == "" {return out, fault("unknown op")}
	out.init = out.name == "init"
	numbers := q.expect_list(q.field_value(inp, "fresh")) or_return
	if len(numbers) > ROWS {return out, fault("too many rows")}
	for value, i in numbers {
		n := number(value) or_return
		if n < 1 {return out, fault("row number below one")}
		out.fresh[i] = u64(n)
	}
	out.fresh_n = len(numbers)
	out.index = number(q.field_value(inp, "index")) or_return
	out.first = number(q.field_value(inp, "first")) or_return
	out.last = number(q.field_value(inp, "last")) or_return
	at := number(q.field_value(inp, "at")) or_return
	if at < 0 {return out, fault("negative time")}
	out.at = u64(at)
	out.cls = class_of(q.field_value(inp, "cls")) or_return
	return
}

View_Row :: struct {
	n:     u64,
	cls:   tc.Run_Class,
	stale: bool,
}

View :: struct {
	count: int,
	rows:  [ROWS]View_Row,
}

Expected :: struct {
	rows:           View,
	selected, open: u64,
	poll_at:        u64,
	answer:         int,
	flag:           bool,
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	st := q.expect_record(q.field_value(row, "st")) or_return
	rows := q.expect_list(q.field_value(st, "rows")) or_return
	if len(rows) > ROWS {return e, fault("too many rows")}
	e.rows.count = len(rows)
	for value, i in rows {
		record := q.expect_record(value) or_return
		n := number(q.field_value(record, "n")) or_return
		e.rows.rows[i].n = u64(n)
		e.rows.rows[i].cls = class_of(q.field_value(record, "cls")) or_return
		e.rows.rows[i].stale = q.expect_bool(q.field_value(record, "stale")) or_return
	}
	selected := number(q.field_value(st, "selected")) or_return
	open := number(q.field_value(st, "open")) or_return
	poll_at := number(q.field_value(st, "pollAt")) or_return
	e.selected, e.open, e.poll_at = u64(selected), u64(open), u64(poll_at)
	e.answer = number(q.field_value(st, "answer")) or_return
	e.flag = q.expect_bool(q.field_value(st, "flag")) or_return
	return
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if !a.init {return false}
	s^ = {answer = -1, kept = true}
	return true
}

scan :: proc(s: ^Replay_State, a: Action) -> bool {
	if s.core.open != 0 {return false}
	fresh: [ROWS]Row
	for i in 0 ..< a.fresh_n {fresh[i].n = a.fresh[i]}
	tc.runs_adopt(&s.core, s.rows[:s.count], fresh[:a.fresh_n])
	for &row in fresh[:a.fresh_n] {
		existed := false
		for old in s.rows[:s.count] {
			if old.n == row.n {existed = true}
		}
		if existed {
			if row.tag != int(row.n) {s.kept = false}
		} else {
			if row.tag != 0 {s.kept = false}
			row.tag = int(row.n)
		}
	}
	s.rows, s.count = fresh, a.fresh_n
	return true
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.init {return false}
	chosen, found := s.answer, s.flag
	s.answer, s.flag = -1, false
	rows := s.rows[:s.count]
	switch a.name {
	case "scan":
		return scan(s, a)
	case "pick":
		tc.runs_pick(&s.core, rows, a.index)
	case "open":
		s.flag = tc.runs_open(&s.core, rows)
	case "back":
		tc.runs_back(&s.core)
	case "refresh":
		tc.runs_refresh(&s.core, rows)
	case "poll":
		s.flag = tc.runs_poll(&s.core, rows, a.first, a.last, a.at)
	case "choose":
		index, more := tc.runs_next(s.core, rows, a.first, a.last)
		s.answer, s.flag = index, more
	case "read":
		if !found || chosen < 0 || chosen >= s.count {return false}
		rows[chosen].class, rows[chosen].stale = a.cls, false
	case:
		return false
	}
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	actual := View{count = s.count}
	for row, i in s.rows[:s.count] {actual.rows[i] = {row.n, row.class, row.stale}}
	ok := q.check_field(diffs, "rows", e.rows, actual)
	ok = q.check_field(diffs, "selected", e.selected, s.core.selected) && ok
	ok = q.check_field(diffs, "open", e.open, s.core.open) && ok
	ok = q.check_field(diffs, "pollAt", e.poll_at, s.core.poll_at) && ok
	ok = q.check_field(diffs, "answer", e.answer, s.answer) && ok
	ok = q.check_field(diffs, "flag", e.flag, s.flag) && ok
	ok = q.check_field(diffs, "tags", true, s.kept) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.name
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name            = "runlist",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
