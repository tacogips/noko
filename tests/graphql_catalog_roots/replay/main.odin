package main

// ITF replay runner for tests/graphql_catalog_roots/model.qnt. Every mutation
// outcome comes from catalog.registry_decide. A mutant build changes one
// decision input, selected with -define:REGISTRY_MUTANT=NAME, and must diverge.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import catalog "../../../odin/catalog"

MUTANT :: #config(REGISTRY_MUTANT, "")

STATE_VARS := [?]string{"s", "inp", "prev"}
S_FIELDS := [?]string{"present", "live", "seq", "writes", "author", "deleter", "visible", "outcome"}
INP_FIELDS := [?]string{"op", "expected", "valid", "room", "principal", "pinned"}

State :: struct {
	initialized, present, live: bool,
	seq, writes:                i64,
	author, deleter, visible:   bool,
	outcome:                    string,
}

Action :: struct {
	op:                            string,
	expected:                      i64,
	valid, room, principal, pinned: bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < 0 || x > 1000 {
		return 0, fault(detail)
	}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.expected = ranged(q.field_value(inp, "expected"), "generation outside the model alphabet") or_return
	act.valid = q.expect_bool(q.field_value(inp, "valid")) or_return
	act.room = q.expect_bool(q.field_value(inp, "room")) or_return
	act.principal = q.expect_bool(q.field_value(inp, "principal")) or_return
	act.pinned = q.expect_bool(q.field_value(inp, "pinned")) or_return
	switch act.op {
	case "init", "register", "update", "delete", "read", "author", "deleter", "reopen":
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: State, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.present = q.expect_bool(q.field_value(st, "present")) or_return
	e.live = q.expect_bool(q.field_value(st, "live")) or_return
	e.seq = ranged(q.field_value(st, "seq"), "seq outside the model alphabet") or_return
	e.writes = ranged(q.field_value(st, "writes"), "writes outside the model alphabet") or_return
	e.author = q.expect_bool(q.field_value(st, "author")) or_return
	e.deleter = q.expect_bool(q.field_value(st, "deleter")) or_return
	e.visible = q.expect_bool(q.field_value(st, "visible")) or_return
	e.outcome = q.expect_string(q.field_value(st, "outcome")) or_return
	return
}

outcome_name :: proc(o: catalog.Registry_Outcome) -> string {
	switch o {
	case .Publish: return "publish"
	case .Forbidden: return "forbidden"
	case .Invalid: return "invalid"
	case .Full: return "full"
	case .Duplicate: return "duplicate"
	case .Missing: return "missing"
	case .Reserved: return "reserved"
	case .Conflict: return "conflict"
	case .Pinned: return "pinned"
	}
	return "other"
}

mutate :: proc(st: ^State, act: Action) {
	authority: [16]u8
	authority[0] = 1
	head: catalog.Head
	if st.present {
		head = {key = {authority = authority, id = "demo", sequence = st.seq}, ordinal = 1, live = st.live, user_owned = true}
	}
	operation: catalog.Registry_Operation
	switch act.op {
	case "update": operation = .Update
	case "delete": operation = .Delete
	case: operation = .Register
	}
	expected := catalog.Snapshot{authority = authority, id = "demo", sequence = act.expected}
	author := st.author
	fence := !act.pinned
	when MUTANT == "skip_revision" {
		expected.sequence = st.seq
	}
	when MUTANT == "ignore_author" {
		author = true
	}
	when MUTANT == "skip_fence" {
		fence = true
	}
	decision := catalog.registry_decide({
		operation = operation, live_principal = act.principal, author = author, delete = st.deleter,
		input_valid = act.valid, capacity = act.room, exists = st.present, head = head,
		expected = expected, ordinal = 1, exclusive_fence = fence,
	})
	st.outcome = outcome_name(decision.outcome)
	if decision.outcome != .Publish {
		return
	}
	st.present = true
	st.live = decision.next.live
	st.seq = decision.next.key.sequence
	st.writes += 1
	st.visible = st.live
}

apply_init :: proc(st: ^State, act: Action) -> bool {
	if act.op != "init" {
		return false
	}
	st^ = State{initialized = true, author = true, deleter = true, outcome = "init"}
	return true
}

apply_step :: proc(st: ^State, act: Action) -> bool {
	if !st.initialized {
		return false
	}
	switch act.op {
	case "register", "update", "delete":
		mutate(st, act)
	case "read":
		st.outcome = "read" if st.present && st.live else "hidden"
	case "author":
		st.author = !st.author
		st.outcome = "grant"
	case "deleter":
		st.deleter = !st.deleter
		st.outcome = "grant"
	case "reopen":
		st.outcome = "reopened"
	case:
		return false
	}
	return true
}

compare :: proc(st: ^State, e: State, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "outcome", e.outcome, st.outcome)
	ok = q.check_field(diffs, "present", e.present, st.present) && ok
	ok = q.check_field(diffs, "live", e.live, st.live) && ok
	ok = q.check_field(diffs, "seq", e.seq, st.seq) && ok
	ok = q.check_field(diffs, "writes", e.writes, st.writes) && ok
	ok = q.check_field(diffs, "author", e.author, st.author) && ok
	ok = q.check_field(diffs, "deleter", e.deleter, st.deleter) && ok
	ok = q.check_field(diffs, "visible", e.visible, st.visible) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, State, Action) {
		name            = "graphql-catalog-roots",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
