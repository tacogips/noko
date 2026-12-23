package main

// ITF replay runner for odin/publicsessions/public_sessions.qnt. Trace text is
// untrusted. Every step drives the public publicsessions decisions from the
// decoded inputs alone. Expected state is read only in compare.
//
// -define:PUBLIC_SESSIONS_MUTANT=NAME applies one targeted fault to what the
// replay hands to production. Known names are filter and truncation.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ps ".."

MUTANT :: #config(PUBLIC_SESSIONS_MUTANT, "")

STATE_VARS := [?]string{"inp", "runs", "accepted", "matched", "visitOrder", "cutNodes", "truncated"}
INP_FIELDS := [?]string{"op", "id", "parent", "startMs", "cause", "rev", "wait", "text", "limit"}
RUN_FIELDS := [?]string{"id", "parent", "startMs", "cause", "rev", "wait"}

CAPACITY :: 5
MAX_NUMBER :: 1001

Op :: enum u8 {Init, Declare, Query, Walk}

Saved :: struct {
	id, parent, start: u64,
	cause:             ps.Cause,
	rev:               u64,
	wait:              bool,
}

Action :: struct {
	op:    Op,
	saved: Saved,
	text:  [16]u8,
	size:  int,
	limit: int,
}

Ids :: struct {
	n:  int,
	id: [CAPACITY]u64,
}

Runs :: struct {
	n:     int,
	items: [CAPACITY]Saved,
}

Expected :: struct {
	runs:                Runs,
	accepted, truncated: bool,
	matched, order, cut: Ids,
}

State :: Expected

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

get_str :: proc(r: q.Record, name: string) -> (v: string, err: q.Decode_Error) {
	s, e := q.expect_string(q.field_value(r, name))
	if e != nil {return "", q.in_field(e, name)}
	return s, nil
}

get_bool :: proc(r: q.Record, name: string) -> (v: bool, err: q.Decode_Error) {
	b, e := q.expect_bool(q.field_value(r, name))
	if e != nil {return false, q.in_field(e, name)}
	return b, nil
}

get_int :: proc(r: q.Record, name: string) -> (v: u64, err: q.Decode_Error) {
	n, e := q.expect_int(q.field_value(r, name), i64)
	if e != nil {return 0, q.in_field(e, name)}
	if n < 0 || n >= MAX_NUMBER {return 0, fault("integer out of range")}
	return u64(n), nil
}

get_ids :: proc(r: q.Record, name: string) -> (v: Ids, err: q.Decode_Error) {
	list, e := q.expect_list(q.field_value(r, name))
	if e != nil {return v, q.in_field(e, name)}
	if len(list) > CAPACITY {return v, fault("list too long")}
	for item, i in list {
		n := q.expect_int(item, i64) or_return
		if n <= 0 || n >= MAX_NUMBER {return v, fault("id out of range")}
		v.id[i] = u64(n)
	}
	v.n = len(list)
	return
}

parse_cause :: proc(text: string) -> (ps.Cause, q.Decode_Error) {
	switch text {
	case "", "none": return .None, nil
	case "succeeded": return .Succeeded, nil
	case "failed": return .Failed, nil
	case "cancelled": return .Cancelled, nil
	}
	return .None, fault("unknown cause")
}

get_saved :: proc(r: q.Record) -> (v: Saved, err: q.Decode_Error) {
	v.id = get_int(r, "id") or_return
	v.parent = get_int(r, "parent") or_return
	v.start = get_int(r, "startMs") or_return
	v.cause = parse_cause(get_str(r, "cause") or_return) or_return
	v.rev = get_int(r, "rev") or_return
	v.wait = get_bool(r, "wait") or_return
	return
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	rec, e := q.expect_record(q.field_value(row, "inp"))
	if e != nil {return act, q.in_field(e, "inp")}
	q.require_exact_fields(rec, INP_FIELDS[:]) or_return
	switch get_str(rec, "op") or_return {
	case "init": act.op = .Init
	case "declare": act.op = .Declare
	case "query": act.op = .Query
	case "walk": act.op = .Walk
	case: return act, fault("unknown operation")
	}
	act.saved = get_saved(rec) or_return
	text := get_str(rec, "text") or_return
	if len(text) > len(act.text) {return act, fault("text too long")}
	act.size = copy(act.text[:], text)
	act.limit = int(get_int(rec, "limit") or_return)
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	list, le := q.expect_list(q.field_value(row, "runs"))
	if le != nil {return e, q.in_field(le, "runs")}
	if len(list) > CAPACITY {return e, fault("too many runs")}
	for item, i in list {
		rec, re := q.expect_record(item)
		if re != nil {return e, q.in_field(re, "runs")}
		q.require_exact_fields(rec, RUN_FIELDS[:]) or_return
		e.runs.items[i] = get_saved(rec) or_return
	}
	e.runs.n = len(list)
	e.accepted = get_bool(row, "accepted") or_return
	e.truncated = get_bool(row, "truncated") or_return
	e.matched = get_ids(row, "matched") or_return
	e.order = get_ids(row, "visitOrder") or_return
	e.cut = get_ids(row, "cutNodes") or_return
	return
}

reset_answer :: proc(s: ^State, accepted: bool) {
	s.accepted, s.truncated = accepted, false
	s.matched, s.order, s.cut = {}, {}, {}
}

run_query :: proc(s: ^State, a: Action) {
	text := a.text
	filter, known := ps.filter_parse(string(text[:a.size]))
	reset_answer(s, false)
	if !known {return}
	rows: [CAPACITY]ps.Row
	for i in 0 ..< s.runs.n {
		saved := s.runs.items[i]
		facts := ps.Facts{saved.cause, saved.rev, saved.wait}
		when MUTANT == "filter" {
			facts.wait_pending = false
		}
		status, ok := ps.lifecycle_status(facts)
		if !ok {return}
		rows[i] = {run_id = saved.id, start_ms = saved.start, status = status}
		if !ps.row_set_workflow(&rows[i], "w") {return}
	}
	page, ok := ps.select(rows[:s.runs.n], {filter = filter, limit = a.limit})
	if !ok {return}
	s.accepted = true
	s.matched.n = min(page.count, CAPACITY)
	for i in 0 ..< s.matched.n {
		s.matched.id[i] = page.items[i].run_id
	}
}

run_walk :: proc(s: ^State, a: Action) {
	nodes: [CAPACITY]ps.Child
	for i in 0 ..< s.runs.n {
		saved := s.runs.items[i]
		nodes[i] = {id = saved.id, parent = saved.parent, start_ms = saved.start}
	}
	limit := a.limit
	when MUTANT == "truncation" {
		if limit > 0 {limit += 1}
	}
	out: [CAPACITY + 1]ps.Entry
	result, ok := ps.rollup(nodes[:s.runs.n], a.saved.id, limit, out[:])
	reset_answer(s, ok)
	if !ok {return}
	s.truncated = result.truncated
	for entry in out[:min(result.count, CAPACITY)] {
		s.order.id[s.order.n] = entry.id
		s.order.n += 1
		if entry.truncated_children {
			s.cut.id[s.cut.n] = entry.id
			s.cut.n += 1
		}
	}
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init {return false}
	s^ = {}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Declare:
		if s.runs.n >= CAPACITY {return false}
		s.runs.items[s.runs.n] = a.saved
		s.runs.n += 1
		reset_answer(s, true)
	case .Query:
		run_query(s, a)
	case .Walk:
		run_walk(s, a)
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "runs", true, e.runs == s.runs)
	ok = q.check_field(diffs, "accepted", e.accepted, s.accepted) && ok
	ok = q.check_field(diffs, "truncated", e.truncated, s.truncated) && ok
	ok = q.check_field(diffs, "matched", true, e.matched == s.matched) && ok
	ok = q.check_field(diffs, "visitOrder", true, e.order == s.order) && ok
	ok = q.check_field(diffs, "cutNodes", true, e.cut == s.cut) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init: return "init"
	case .Declare: return "declare"
	case .Query: return "query"
	case .Walk: return "walk"
	}
	return "?"
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "publicsessions",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
