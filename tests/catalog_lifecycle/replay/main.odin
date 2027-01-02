package main

// ITF replay runner for odin/catalog/lifecycle.qnt. It reaches production only
// through the public catalog.extend_layout and catalog.supported_extensions.
// The runner builds every decision input from its own state and the recorded
// write name. Nothing from the expected state is copied into it.
//
// A mutant build is selected with -define:LIFECYCLE_MUTANT=NAME. It breaks one
// upgrade or refusal rule and must diverge from a directed trace.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import catalog "../../../odin/catalog"

MUTANT :: #config(LIFECYCLE_MUTANT, "")

STATE_VARS := [?]string{"store", "writes", "refused", "previous", "inp"}
EXTENSION_FIELDS := [?]string{"marker", "facts", "definitions"}

Action :: struct { op: string }

State :: struct {
	initialized:     bool,
	store, previous: catalog.Extensions,
	writes:          i64,
	refused:         bool,
}

Expected :: State

fault_of :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	act.op = q.expect_string(q.field_value(row, "inp")) or_return
	switch act.op {
	case "init", "ordinary", "toggle", "consolidation", "edit", "refuse":
	case:
		return act, fault_of("unknown write")
	}
	return
}

decode_extensions :: proc(v: q.Value) -> (e: catalog.Extensions, err: q.Decode_Error) {
	row := q.expect_record(v) or_return
	q.require_exact_fields(row, EXTENSION_FIELDS[:]) or_return
	e.marker = q.expect_bool(q.field_value(row, "marker")) or_return
	e.facts = q.expect_bool(q.field_value(row, "facts")) or_return
	e.definitions = q.expect_bool(q.field_value(row, "definitions")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	e.store = decode_extensions(q.field_value(row, "store")) or_return
	e.previous = decode_extensions(q.field_value(row, "previous")) or_return
	e.writes = q.expect_int(q.field_value(row, "writes"), i64) or_return
	e.refused = q.expect_bool(q.field_value(row, "refused")) or_return
	return
}

apply_init :: proc(st: ^State, a: Action) -> bool {
	if a.op != "init" {
		return false
	}
	st^ = State{initialized = true}
	return true
}

apply_step :: proc(st: ^State, a: Action) -> bool {
	if !st.initialized || !catalog.supported_extensions(st.store) {
		return false
	}
	kind: catalog.Write_Kind
	switch a.op {
	case "ordinary":
		kind = .Ordinary
	case "toggle":
		kind = .Toggle
	case "consolidation":
		kind = .Consolidation
	case "edit":
		kind = .Edit
	case "refuse":
		st.previous = st.store
		st.refused = true
		when MUTANT == "refusal_advances" {
			st.writes += 1
		}
		return true
	case:
		return false
	}
	next := catalog.extend_layout(st.store, kind)
	when MUTANT == "ordinary_upgrades" {
		if kind == .Ordinary {
			next = catalog.JOINT_EXTENSIONS
		}
	}
	when MUTANT == "toggle_stays_single" {
		if kind == .Toggle {
			next = st.store
			next.marker = true
		}
	}
	when MUTANT == "consolidation_drops_prior" {
		if kind == .Consolidation {
			next = {facts = true}
		}
	}
	when MUTANT == "edit_ignored" {
		if kind == .Edit {
			next = st.store
		}
	}
	st.previous = st.store
	st.store = next
	st.writes += 1
	st.refused = false
	return true
}

compare :: proc(st: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "store", e.store, st.store)
	ok = q.check_field(diffs, "previous", e.previous, st.previous) && ok
	ok = q.check_field(diffs, "writes", e.writes, st.writes) && ok
	ok = q.check_field(diffs, "refused", e.refused, st.refused) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "catalog-lifecycle",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
