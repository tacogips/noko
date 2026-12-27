package main

import "core:mem"
import "core:os"
import evs ".."
import q "../../../vendor/raven/quint-odin"

Action :: struct {
	op: enum {Init, Correct, Attempt},
	key, original, caller, holder, cut: int,
	grant, room: bool,
}

Entry :: struct {
	phase: evs.Redispatch_Phase,
	binding: int,
	starts, lineage: int,
}

Expected :: struct {
	entries: [2]Entry,
	corrected: bool,
	result, ordinary, replies, personas: int,
}

Run :: struct {
	state: Expected,
	rows: [5]evs.Receipt,
	count: int,
}

fault :: proc(text: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, text, 0}
}

integer :: proc(row: q.Record, field: string, low, high: int) -> (out: int, err: q.Decode_Error) {
	out = q.expect_int(q.field_value(row, field), int) or_return
	if out < low || out > high {return 0, fault(field)}
	return
}

action :: proc(row: q.Record, _: mem.Allocator) -> (out: Action, err: q.Decode_Error) {
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, {"op", "key", "original", "caller", "holder", "grant", "room", "cut"}) or_return
	switch q.expect_string(q.field_value(inp, "op")) or_return {
	case "init": out.op = .Init
	case "attempt": out.op = .Attempt
	case "correct": out.op = .Correct
	case: return {}, fault("op")
	}
	out.key = integer(inp, "key", 0, 1) or_return
	out.original = integer(inp, "original", 0, 2) or_return
	out.caller = integer(inp, "caller", 0, 1) or_return
	out.holder = integer(inp, "holder", 0, 1) or_return
	out.cut = integer(inp, "cut", 0, 6) or_return
	out.grant = q.expect_bool(q.field_value(inp, "grant")) or_return
	out.room = q.expect_bool(q.field_value(inp, "room")) or_return
	return
}

expected :: proc(row: q.Record, _: mem.Allocator) -> (out: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, {"inp", "entries", "correction", "result", "ordinary", "replyWrites", "personaWrites"}) or_return
	items := q.expect_list(q.field_value(row, "entries")) or_return
	if len(items) != len(out.entries) {return {}, fault("entries")}
	for item, i in items {
		entry := q.expect_record(item) or_return
		q.require_exact_fields(entry, {"phase", "binding", "starts", "lineage"}) or_return
		phase := integer(entry, "phase", 0, 4) or_return
		out.entries[i].phase = evs.Redispatch_Phase(phase)
		out.entries[i].binding = integer(entry, "binding", -1, 4) or_return
		out.entries[i].starts = integer(entry, "starts", 0, 1) or_return
		out.entries[i].lineage = integer(entry, "lineage", 0, 1) or_return
	}
	out.corrected = q.expect_bool(q.field_value(row, "correction")) or_return
	out.result = integer(row, "result", 0, 3) or_return
	out.ordinary = integer(row, "ordinary", 1, 2) or_return
	out.replies = integer(row, "replyWrites", 0, 0) or_return
	out.personas = integer(row, "personaWrites", 0, 0) or_return
	return
}

project_ordinary :: proc(r: ^Run) -> int {
	keys: [len(r.rows)]evs.Key
	indices: [len(r.rows)]int
	used := 0
	for row, i in r.rows[:r.count] {
		if row.original_receipt_id == "" {
			keys[used], indices[used] = evs.receipt_key(row), i
			used += 1
		}
	}
	plan := evs.match_and_deduplicate(keys[:used], keys[0], .Emit, false)
	if plan.step != .Duplicate {return 0}
	return 2 if r.rows[indices[plan.existing]].outcome == .Failed else 1
}

init :: proc(r: ^Run, a: Action) -> bool {
	if a.op != .Init {return false}
	r^ = {}
	r.rows[0] = {receipt_id = "original-0", source_id = "source", event_id = "event",
	             rule_id = "r0", envelope = "retained", outcome = .Dispatched,
	             detail = "1", agent_access = .Read_Only, envelope_matches = true}
	r.rows[1] = {receipt_id = "original-1", source_id = "source", event_id = "event",
	             rule_id = "r1", envelope = "retained", outcome = .Dispatched,
	             detail = "2", agent_access = .Read_Only, envelope_matches = true}
	r.count = 2
	for &entry in r.state.entries {
		entry.binding = -1
	}
	r.state.ordinary = project_ordinary(r)
	return true
}

record_child :: proc(r: ^Run, entry: ^Entry, selected, key: int) -> bool {
	if r.count >= len(r.rows) || selected < 0 {return false}
	row := r.rows[selected]
	row.original_receipt_id = row.receipt_id
	row.receipt_id = "new-0" if key == 0 else "new-1"
	r.rows[r.count] = row
	r.count += 1
	entry.lineage += 1
	return true
}

step :: proc(r: ^Run, a: Action) -> bool {
	r.state.result = 0
	if a.op == .Correct {
		if !r.state.corrected {
			row := r.rows[0]
			row.outcome, row.agent_access, row.detail = .Failed, .None, evs.UNRECORDED_AGENT
			r.rows[r.count] = row
			r.count += 1
		}
		r.state.corrected = true
		r.state.ordinary = project_ordinary(r)
		return true
	}
	if a.op != .Attempt {return false}
	ids := [?]string{"original-0", "original-1", "missing"}
	selected, status := evs.select_original(r.rows[:r.count], ids[a.original], "source")
	verdict := evs.agent_verdict({agents = true, granted = a.grant, route_ok = true,
	                             level = .Read_Only, limit = .Read_Only})
	authorized := status == .Eligible && a.caller == a.holder && verdict == .Launch
	binding := a.original * 2
	if selected >= 0 && r.rows[selected].outcome == .Failed {binding += 1}
	entry := &r.state.entries[a.key]
	matching := entry.phase == .Absent || entry.binding == binding
	decision := evs.redispatch_decide(entry.phase, authorized, matching, a.room)
	switch decision {
	case .Deny:
	case .Return:
		r.state.result = 3
	case .Uncertain:
		r.state.result = 1
	case .Recover:
		if a.room && a.cut >= 5 && entry.lineage == 0 && !record_child(r, entry, selected, a.key) {return false}
		r.state.result = 2
		if entry.lineage == 1 && a.cut == 6 {
			entry.phase = .Published
			r.state.result = 3
		}
	case .Bind:
		if a.cut == 0 {return true}
		entry.phase, entry.binding = .Bound, binding
		r.state.result = 1
		if a.cut >= 2 && evs.redispatch_may_issue(entry.phase, true, true, false) {
			entry.phase = .Issued
			if a.cut >= 3 {entry.starts += 1}
			if a.cut >= 4 {
				entry.phase = .Confirmed
				r.state.result = 2
			}
			if a.cut >= 5 && !record_child(r, entry, selected, a.key) {return false}
			if a.cut == 6 {
				entry.phase = .Published
				r.state.result = 3
			}
		}
	}
	r.state.ordinary = project_ordinary(r)
	return true
}

compare :: proc(r: ^Run, x: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	s := &r.state
	ok := q.check_field(diffs, "result", x.result, s.result)
	ok = q.check_field(diffs, "ordinary", x.ordinary, s.ordinary) && ok
	ok = q.check_field(diffs, "replyWrites", x.replies, s.replies) && ok
	ok = q.check_field(diffs, "personaWrites", x.personas, s.personas) && ok
	ok = q.check_field(diffs, "correction", x.corrected, s.corrected) && ok
	names := [2][4]string{{"phase[0]", "binding[0]", "starts[0]", "lineage[0]"},
	                     {"phase[1]", "binding[1]", "starts[1]", "lineage[1]"}}
	for actual, i in s.entries {
		want := x.entries[i]
		ok = q.check_field(diffs, names[i][0], int(want.phase), int(actual.phase)) && ok
		ok = q.check_field(diffs, names[i][1], want.binding, actual.binding) && ok
		ok = q.check_field(diffs, names[i][2], want.starts, actual.starts) && ok
		ok = q.check_field(diffs, names[i][3], want.lineage, actual.lineage) && ok
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init: return "init"
	case .Correct: return "correct"
	case .Attempt: return "attempt"
	}
	return ""
}

main :: proc() {
	os.exit(q.run_cli(q.Driver(Run, Expected, Action){
		name = "redispatch", decode_action = action, decode_expected = expected,
		apply_init = init, apply_step = step, compare = compare, action_name = action_name,
	}))
}
