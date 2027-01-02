package main

// ITF replay runner for odin/doctorstorage/model.qnt. Each row decodes its
// operation and inputs from `inp` and the expected observables from `s`. The
// steps call the public production decisions of odin/doctorstorage. Expected
// values are only compared. Mutant builds use -define:DS_MUTANT=NAME with NAME
// ties, charge, drop, wrap or visible, and must diverge.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ds ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"scope", "isOpen", "name", "remaining", "pending", "rows", "reason", "result", "total", "shown"}
INP_FIELDS := [?]string{"op", "scope", "root", "kind", "len", "depth", "name", "num"}
ROW_FIELDS := [?]string{"name", "bytes"}
PATHS := [?]string{"/s/n0", "/s/n1", "/s/n2", "/s/n3"}
MUTANT :: #config(DS_MUTANT, "")
MAX_MODEL_ROWS :: 4

Op :: enum u8 {
	Start,
	Begin,
	Open,
	Visit,
	Interrupt,
	Close,
	Finish,
}

Action :: struct {
	op:    Op,
	scope: ds.Scope,
	root:  ds.Root,
	kind:  ds.Kind,
	stat_failed: bool,
	size:  u64,
	depth: int,
	name:  int,
	num:   int,
}

Small_Row :: struct {
	name:  int,
	bytes: u64,
}

Observed :: struct {
	scope:     ds.Scope,
	is_open:   bool,
	name:      int,
	remaining: int,
	pending:   u64,
	rows:      [MAX_MODEL_ROWS]Small_Row,
	row_count: int,
	reason:    string,
	result:    string,
	total:     u64,
	shown:     [MAX_MODEL_ROWS]int,
	shown_count: int,
}

State :: struct {
	using seen: Observed,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: int, detail: string) -> (out: int, err: q.Decode_Error) {
	x := q.expect_int(v, int) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

// Must equal MAX_SUM in model.qnt.
MODEL_CEILING :: u64(1_000_000_000_000)

// Small sizes keep their value. Sizes in the upper half of the model range keep
// their distance from the ceiling, now the u64 ceiling. A sum of such sizes
// overflows u64 exactly when the model sum exceeds its ceiling.
size_value :: proc(v: q.Value) -> (out: u64, err: q.Decode_Error) {
	big := q.expect_big(v) or_return
	n, ok := ds.parse_top(string(big))
	if !ok || n > MODEL_CEILING {return 0, fault("size outside the model range")}
	if n > MODEL_CEILING / 2 {return max(u64) - (MODEL_CEILING - n), nil}
	return n, nil
}

decode_op :: proc(name: string) -> (Op, bool) {
	switch name {
	case "start": return .Start, true
	case "begin": return .Begin, true
	case "open": return .Open, true
	case "visit": return .Visit, true
	case "interrupt": return .Interrupt, true
	case "close": return .Close, true
	case "finish": return .Finish, true
	}
	return .Start, false
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (r: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	op_name := q.expect_string(q.field_value(inp, "op")) or_return
	known: bool
	r.op, known = decode_op(op_name)
	if !known {return r, fault("unknown op")}
	scope_name := q.expect_string(q.field_value(inp, "scope")) or_return
	r.scope, known = ds.scope_of(scope_name)
	if !known {return r, fault("unknown scope")}
	root := q.expect_string(q.field_value(inp, "root")) or_return
	switch root {
	case "user": r.root = .User
	case "project": r.root = .Project
	case: return r, fault("unknown root")
	}
	kind := q.expect_string(q.field_value(inp, "kind")) or_return
	switch kind {
	case "dir": r.kind = .Directory
	case "link": r.kind = .Link
	case "other": r.kind = .Other
	case "missing": r.stat_failed = true
	case: return r, fault("unknown kind")
	}
	r.size = size_value(q.field_value(inp, "len")) or_return
	r.depth = ranged(q.field_value(inp, "depth"), 0, 65, "depth outside the model alphabet") or_return
	r.name = ranged(q.field_value(inp, "name"), 0, len(PATHS) - 1, "name outside the model alphabet") or_return
	r.num = ranged(q.field_value(inp, "num"), 0, 20, "number outside the model alphabet") or_return
	return r, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (r: Observed, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	s := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(s, S_FIELDS[:]) or_return
	scope_name := q.expect_string(q.field_value(s, "scope")) or_return
	known: bool
	r.scope, known = ds.scope_of(scope_name)
	if !known {return r, fault("unknown scope")}
	r.is_open = q.expect_bool(q.field_value(s, "isOpen")) or_return
	r.name = ranged(q.field_value(s, "name"), 0, len(PATHS) - 1, "name outside the model alphabet") or_return
	r.remaining = ranged(q.field_value(s, "remaining"), 0, 3, "budget outside the model alphabet") or_return
	r.pending = size_value(q.field_value(s, "pending")) or_return
	r.reason = q.expect_string(q.field_value(s, "reason")) or_return
	r.result = q.expect_string(q.field_value(s, "result")) or_return
	r.total = size_value(q.field_value(s, "total")) or_return
	rows := q.expect_list(q.field_value(s, "rows")) or_return
	if len(rows) > MAX_MODEL_ROWS {return r, fault("too many rows")}
	r.row_count = len(rows)
	for value, i in rows {
		record := q.expect_record(value) or_return
		q.require_exact_fields(record, ROW_FIELDS[:]) or_return
		r.rows[i].name = ranged(q.field_value(record, "name"), 0, len(PATHS) - 1, "row name") or_return
		r.rows[i].bytes = size_value(q.field_value(record, "bytes")) or_return
	}
	shown := q.expect_list(q.field_value(s, "shown")) or_return
	if len(shown) > MAX_MODEL_ROWS {return r, fault("too many visible rows")}
	r.shown_count = len(shown)
	for value, i in shown {
		r.shown[i] = ranged(value, 0, len(PATHS) - 1, "visible name") or_return
	}
	return r, nil
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != .Start {return false}
	s^ = {}
	s.reason, s.result = "none", "open"
	return true
}

visit :: proc(s: ^State, a: Action) {
	left, cut := ds.charge(a.depth, s.remaining)
	when MUTANT == "charge" {
		if cut == .Depth_Cutoff {s.remaining -= 1}
	}
	if cut != .None {
		s.reason = ds.reason_name(cut)
		return
	}
	s.remaining = left
	if a.stat_failed {
		s.reason = ds.reason_name(.Stat_Failed)
		return
	}
	more := ds.contribution(a.kind, a.size)
	sum, ok := ds.add_bytes(s.pending, more)
	when MUTANT == "wrap" {
		sum, ok = s.pending + more, true
	}
	when MUTANT == "drop" {
		sum = more
	}
	if !ok {
		s.result, s.reason = "refused", "overflow"
		return
	}
	s.pending, s.reason = sum, "none"
}

finish :: proc(s: ^State, top: int) {
	rows: [MAX_MODEL_ROWS]ds.Row
	for i in 0 ..< s.row_count {
		rows[i] = ds.Row{PATHS[s.rows[i].name], s.rows[i].bytes, i}
	}
	view := rows[:s.row_count]
	total, ok := ds.rank(view)
	if !ok {
		s.result, s.reason = "refused", "overflow"
		return
	}
	count := ds.visible_count(u64(top), len(view))
	when MUTANT == "ties" {
		if len(view) > 1 && view[0].bytes == view[1].bytes {
			view[0], view[1] = view[1], view[0]
		}
	}
	when MUTANT == "visible" {
		total = 0
		for row in view[:count] {total += row.bytes}
	}
	s.total, s.result = total, "done"
	s.shown_count = count
	for row, i in view[:count] {
		for path, name in PATHS {
			if path == row.path {s.shown[i] = name}
		}
	}
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Start:
		return false
	case .Begin:
		s^ = {}
		s.scope, s.reason, s.result = a.scope, "none", "open"
	case .Open:
		if s.is_open || s.row_count >= MAX_MODEL_ROWS {return false}
		if !ds.selected(s.scope, a.root) {
			s.reason = "wrong_scope"
			return true
		}
		s.is_open, s.name, s.remaining, s.pending, s.reason = true, a.name, a.num, 0, "none"
	case .Visit:
		if !s.is_open {return false}
		visit(s, a)
	case .Interrupt:
		if !s.is_open {return false}
		s.reason = ds.reason_name(.Interrupted)
	case .Close:
		if !s.is_open || s.row_count >= MAX_MODEL_ROWS {return false}
		s.rows[s.row_count] = {s.name, s.pending}
		s.row_count += 1
		s.is_open, s.pending, s.remaining = false, 0, 0
	case .Finish:
		if s.is_open {return false}
		finish(s, a.num)
	}
	return true
}

compare :: proc(s: ^State, e: Observed, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "scope", e.scope, s.scope)
	ok = q.check_field(diffs, "isOpen", e.is_open, s.is_open) && ok
	ok = q.check_field(diffs, "name", e.name, s.name) && ok
	ok = q.check_field(diffs, "remaining", e.remaining, s.remaining) && ok
	ok = q.check_field(diffs, "pending", e.pending, s.pending) && ok
	ok = q.check_field(diffs, "reason", e.reason, s.reason) && ok
	ok = q.check_field(diffs, "result", e.result, s.result) && ok
	ok = q.check_field(diffs, "total", e.total, s.total) && ok
	ok = q.check_field(diffs, "rowCount", e.row_count, s.row_count) && ok
	ok = q.check_field(diffs, "shownCount", e.shown_count, s.shown_count) && ok
	for i in 0 ..< MAX_MODEL_ROWS {
		if i < e.row_count {
			ok = q.check_field(diffs, "rowName", e.rows[i].name, s.rows[i].name) && ok
			ok = q.check_field(diffs, "rowBytes", e.rows[i].bytes, s.rows[i].bytes) && ok
		}
		if i < e.shown_count {
			ok = q.check_field(diffs, "shown", e.shown[i], s.shown[i]) && ok
		}
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Start: return "start"
	case .Begin: return "begin"
	case .Open: return "open"
	case .Visit: return "visit"
	case .Interrupt: return "interrupt"
	case .Close: return "close"
	case .Finish: return "finish"
	}
	return "?"
}

cleanup :: proc(s: ^State) {}

main :: proc() {
	driver := q.Driver(State, Observed, Action){
		name            = "doctorstorage",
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
