package main

// ITF replay runner for tests/graphql_public_catalog/public_catalog.qnt. Every
// verdict comes from odin/publiccatalog. A mutant build changes one input of a
// production decision, selected with -define:PUBLIC_CATALOG_MUTANT=NAME, and
// must diverge from the model.

import "core:mem"
import "core:os"
import "core:strconv"
import q "../../../vendor/raven/quint-odin"
import pc "../../../odin/publiccatalog"

MUTANT :: #config(PUBLIC_CATALOG_MUTANT, "")

WORKFLOW :: "demo"
REPLACEMENT :: "merged"
USER_ORIGIN :: "u/demo"
PROJECT_ORIGIN :: "p/demo"
FOREIGN_ORIGIN :: "x/demo"
SOURCE_IDS := [8]string{"s0", "s1", "s2", "s3", "s4", "s5", "s6", "s7"}

STATE_VARS := [?]string{"s", "inp", "prev"}
S_FIELDS := [?]string{"user", "reserved", "shadow", "active", "rev", "writes", "retired", "removed", "outcome"}
INP_FIELDS := [?]string{"op", "scope", "origin", "expected", "fence", "overwrite", "author", "deleter", "switcher", "joiner", "sources", "retire"}

State :: struct {
	initialized, user, reserved, shadow, active: bool,
	rev, writes, retired, removed:               i64,
	outcome:                                     string,
}

Action :: struct {
	op, scope, origin, fence, retire:            string,
	expected, sources:                           i64,
	overwrite, author, deleter, switcher, joiner: bool,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < 0 || x > 1000 { return 0, fault(detail) }
	return x, nil
}

one_of :: proc(v: q.Value, allowed: []string) -> (out: string, err: q.Decode_Error) {
	text := q.expect_string(v) or_return
	// Return the static spelling, which outlives the step arena.
	for name in allowed {
		if name == text { return name, nil }
	}
	return "", fault("value outside the model alphabet")
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = one_of(q.field_value(inp, "op"), []string{"init", "shadow", "register", "update", "delete", "activate", "deactivate", "consolidate"}) or_return
	act.scope = one_of(q.field_value(inp, "scope"), []string{"auto", "project", "user"}) or_return
	act.origin = one_of(q.field_value(inp, "origin"), []string{"none", "user", "project", "foreign", "blank"}) or_return
	act.fence = one_of(q.field_value(inp, "fence"), []string{"none", "active", "inactive"}) or_return
	act.retire = one_of(q.field_value(inp, "retire"), []string{"deactivate", "delete"}) or_return
	act.expected = ranged(q.field_value(inp, "expected"), "revision outside the model alphabet") or_return
	act.sources = ranged(q.field_value(inp, "sources"), "source count outside the model alphabet") or_return
	if act.sources > len(SOURCE_IDS) { return act, fault("too many sources") }
	act.overwrite = q.expect_bool(q.field_value(inp, "overwrite")) or_return
	act.author = q.expect_bool(q.field_value(inp, "author")) or_return
	act.deleter = q.expect_bool(q.field_value(inp, "deleter")) or_return
	act.switcher = q.expect_bool(q.field_value(inp, "switcher")) or_return
	act.joiner = q.expect_bool(q.field_value(inp, "joiner")) or_return
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: State, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.user = q.expect_bool(q.field_value(st, "user")) or_return
	e.reserved = q.expect_bool(q.field_value(st, "reserved")) or_return
	e.shadow = q.expect_bool(q.field_value(st, "shadow")) or_return
	e.active = q.expect_bool(q.field_value(st, "active")) or_return
	e.rev = ranged(q.field_value(st, "rev"), "rev outside the model alphabet") or_return
	e.writes = ranged(q.field_value(st, "writes"), "writes outside the model alphabet") or_return
	e.retired = ranged(q.field_value(st, "retired"), "retired outside the model alphabet") or_return
	e.removed = ranged(q.field_value(st, "removed"), "removed outside the model alphabet") or_return
	e.outcome = q.expect_string(q.field_value(st, "outcome")) or_return
	return
}

outcome_name :: proc(code: pc.Code) -> string {
	#partial switch code {
	case .None: return "publish"
	case .Forbidden: return "forbidden"
	case .Duplicate_Workflow: return "duplicate"
	case .Immutable_Workflow: return "immutable"
	case .Workflow_Not_Found: return "missing"
	case .Invalid_Origin: return "bad_origin"
	case .Registry_Conflict: return "conflict"
	case .Invalid_Workflow: return "invalid"
	}
	return "other"
}

granted :: proc(act: Action) -> pc.Rights {
	rights: pc.Rights
	if act.author { rights += {.Author} }
	if act.deleter { rights += {.Delete} }
	if act.switcher { rights += {.Activate, .Deactivate} }
	if act.joiner { rights += {.Consolidate} }
	when MUTANT == "skip_delete_grant" {
		rights += {.Delete}
	}
	return rights
}

user_facts :: proc(id, origin: string, active: bool) -> pc.Facts {
	return {workflow_id = id, origin_id = origin, partition = .User, mutable = true, active = active}
}

admitted :: proc(entry: pc.Facts) -> pc.Code {
	when MUTANT == "skip_immutable" {
		return .None
	} else {
		return pc.mutation_admit(entry)
	}
}

// The project entry, when mounted, and then the live user entry.
observed :: proc(st: ^State, out: ^[2]pc.Facts) -> []pc.Facts {
	count := 0
	if st.shadow {
		out[count] = {workflow_id = WORKFLOW, origin_id = PROJECT_ORIGIN, partition = .Project, source_kind = .Package, provenance = .Immutable, active = true}
		count += 1
	}
	if st.user {
		out[count] = user_facts(WORKFLOW, USER_ORIGIN, st.active)
		count += 1
	}
	return out[:count]
}

register :: proc(st: ^State, act: Action) {
	code := pc.rights_admit(granted(act), .Register)
	if code == .None {
		storage: [2]pc.Facts
		entries := observed(st, &storage)
		index, found := pc.resolve_target(entries, WORKFLOW, .Auto, "", false)
		live: pc.Facts
		if found == .None { live = entries[index] }
		_, code = pc.register_decide(live, found == .None, st.reserved, act.overwrite)
		when MUTANT == "skip_immutable" {
			if code == .Immutable_Workflow { code = .None }
		}
	}
	st.outcome = outcome_name(code)
	if code != .None { return }
	st.user, st.reserved, st.active = true, true, true
	st.rev += 1
	st.writes += 1
}

change :: proc(st: ^State, act: Action) {
	operation: pc.Operation
	switch act.op {
	case "update": operation = .Update
	case "delete": operation = .Delete
	case "activate": operation = .Activate
	case: operation = .Deactivate
	}
	code := pc.rights_admit(granted(act), operation)
	write := true
	if code == .None {
		storage: [2]pc.Facts
		entries := observed(st, &storage)
		scope: pc.Scope
		switch act.scope {
		case "project": scope = .Project
		case "user": scope = .User
		}
		origin := ""
		switch act.origin {
		case "user": origin = USER_ORIGIN
		case "project": origin = PROJECT_ORIGIN
		case "foreign": origin = FOREIGN_ORIGIN
		case "blank": origin = " "
		}
		index: int
		index, code = pc.resolve_target(entries, WORKFLOW, scope, origin, act.origin != "none")
		if code == .None { code = admitted(entries[index]) }
		if code == .None {
			supplied_text, live_text: [24]u8
			supplied := strconv.write_int(supplied_text[:], act.expected, 10)
			live := strconv.write_int(live_text[:], st.rev, 10)
			has_supplied := act.expected != 0
			when MUTANT == "skip_revision" {
				has_supplied = false
			}
			code = pc.check_revision(supplied, has_supplied, live)
		}
		if code == .None && (operation == .Activate || operation == .Deactivate) {
			write, code = pc.activation_decide(st.active, act.fence == "active", act.fence != "none", operation == .Activate)
		}
	}
	if code != .None {
		st.outcome = outcome_name(code)
		return
	}
	if !write {
		st.outcome = "unchanged"
		return
	}
	#partial switch operation {
	case .Update:
		st.rev += 1
	case .Delete:
		st.user, st.active = false, false
		st.rev += 1
	case .Activate:
		st.active = true
	case .Deactivate:
		st.active = false
	}
	st.writes += 1
	st.outcome = outcome_name(.None)
}

consolidate :: proc(st: ^State, act: Action) {
	storage: [len(SOURCE_IDS)]pc.Facts
	sources := storage[:act.sources]
	for &source, i in sources { source = user_facts(SOURCE_IDS[i], SOURCE_IDS[i], true) }
	if st.shadow && len(sources) > 0 {
		sources[0].partition = .Project
		sources[0].provenance = .Immutable
		sources[0].mutable = false
		when MUTANT == "skip_immutable" {
			sources[0] = user_facts(SOURCE_IDS[0], SOURCE_IDS[0], true)
		}
	}
	mode: pc.Retire_Mode = .Delete if act.retire == "delete" else .Deactivate
	code := pc.consolidate_admit(pc.DEFAULT_SOURCE_LIMITS, granted(act), mode, sources, REPLACEMENT, st.retired + st.removed > 0)
	st.outcome = outcome_name(code)
	if code != .None { return }
	for source in sources {
		next, removed := pc.retire(source, mode)
		if removed {
			st.removed += 1
		} else if !next.active {
			st.retired += 1
		}
	}
	st.writes += 1
}

apply_init :: proc(st: ^State, act: Action) -> bool {
	if act.op != "init" { return false }
	st^ = State{initialized = true, outcome = "init"}
	return true
}

apply_step :: proc(st: ^State, act: Action) -> bool {
	if !st.initialized { return false }
	switch act.op {
	case "shadow":
		st.shadow = !st.shadow
		st.outcome = "mounted"
	case "register":
		register(st, act)
	case "update", "delete", "activate", "deactivate":
		change(st, act)
	case "consolidate":
		consolidate(st, act)
	case:
		return false
	}
	return true
}

compare :: proc(st: ^State, e: State, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "outcome", e.outcome, st.outcome)
	ok = q.check_field(diffs, "user", e.user, st.user) && ok
	ok = q.check_field(diffs, "reserved", e.reserved, st.reserved) && ok
	ok = q.check_field(diffs, "shadow", e.shadow, st.shadow) && ok
	ok = q.check_field(diffs, "active", e.active, st.active) && ok
	ok = q.check_field(diffs, "rev", e.rev, st.rev) && ok
	ok = q.check_field(diffs, "writes", e.writes, st.writes) && ok
	ok = q.check_field(diffs, "retired", e.retired, st.retired) && ok
	ok = q.check_field(diffs, "removed", e.removed, st.removed) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, State, Action) {
		name            = "graphql-public-catalog",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
