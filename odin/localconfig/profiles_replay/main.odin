package main

// ITF replay of odin/localconfig/profiles.qnt through the public production
// decision. Only the trace inputs drive the runner. After each step the status,
// revision, active name and the whole sorted membership are compared. Build
// with -define:LOCALCONFIG_CATALOG_MUTANT=... for the negative controls.

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import lc ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"rev", "active", "members", "dgen", "status"}
INP_FIELDS := [?]string{"op", "ex", "ea", "name", "gen", "rev", "count"}

Action :: struct {
	op:                        string,
	ex, ea, name, gen, rev, count: i64,
}

Expected :: struct {
	rev, active: i64,
	dgen:        i64, // generation of "default", 0 while absent
	members:     [lc.CATALOG_MAX_PROFILES]i64,
	count:       int,
	status:      string,
}

State :: struct {
	initialized: bool,
	catalog:     lc.Catalog,
	status:      string,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

ranged :: proc(v: q.Value, lo, hi: i64, detail: string) -> (out: i64, err: q.Decode_Error) {
	x := q.expect_int(v, i64) or_return
	if x < lo || x > hi {return 0, fault(detail)}
	return x, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.ex = ranged(q.field_value(inp, "ex"), 0, lc.CATALOG_MAX_REVISION, "ex outside the model alphabet") or_return
	act.ea = ranged(q.field_value(inp, "ea"), 0, 999, "ea outside the model alphabet") or_return
	act.name = ranged(q.field_value(inp, "name"), 0, 999, "name outside the model alphabet") or_return
	act.gen = ranged(q.field_value(inp, "gen"), 0, 999, "gen outside the model alphabet") or_return
	act.rev = ranged(q.field_value(inp, "rev"), 0, lc.CATALOG_MAX_REVISION, "rev outside the model alphabet") or_return
	act.count = ranged(q.field_value(inp, "count"), 0, lc.CATALOG_MAX_PROFILES, "count outside the model alphabet") or_return
	switch act.op {
	case "start", "create", "switch", "remove", "write":
	case "seed":
		if act.count < 1 {return act, fault("seed needs members")}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.rev = ranged(q.field_value(st, "rev"), 0, lc.CATALOG_MAX_REVISION, "rev outside the model alphabet") or_return
	e.active = ranged(q.field_value(st, "active"), 1, 999, "active outside the model alphabet") or_return
	members := q.expect_list(q.field_value(st, "members")) or_return
	if len(members) > lc.CATALOG_MAX_PROFILES {return e, fault("too many members")}
	for member, i in members {
		e.members[i] = ranged(member, 1, 999, "member outside the model alphabet") or_return
	}
	e.count = len(members)
	e.dgen = ranged(q.field_value(st, "dgen"), 0, 999, "dgen outside the model alphabet") or_return
	e.status = q.expect_string(q.field_value(st, "status")) or_return
	return
}

// 1 is "default", n > 1 is "pNNN" and 0 is a name the grammar refuses.
name_of :: proc(id: i64, buf: []u8) -> string {
	if id == 0 {return "Bad"}
	if id == 1 {return lc.CATALOG_DEFAULT_PROFILE}
	return fmt.bprintf(buf, "p%03d", id)
}

member_of :: proc(id: i64) -> lc.Catalog_Member {
	buf: [8]u8
	name, _ := lc.profile_name(name_of(id, buf[:]))
	return {name = name, generation = 0 if id == 1 else u64(id)}
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "start" {return false}
	s^ = {}
	lc.catalog_initial(&s.catalog)
	s.status = "ok"
	s.initialized = true
	return true
}

status_name :: proc(r: lc.Catalog_Reason) -> string {
	switch r {
	case .None: return "ok"
	case .Invalid_Operation: return "invalid_operation"
	case .Exhausted: return "exhausted"
	case .Conflict: return "conflict"
	case .Busy, .IO, .Uncertain: return "storage"
	}
	return "storage"
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if !s.initialized {return false}
	op: lc.Catalog_Op
	switch act.op {
	case "seed":
		s.catalog = {}
		s.catalog.revision = act.rev
		s.catalog.count = int(act.count)
		for i in 0 ..< int(act.count) {s.catalog.members[i] = member_of(i64(i + 1))}
		s.catalog.active = s.catalog.members[0].name
		s.status = "ok"
		return lc.valid_catalog(&s.catalog)
	case "write":
		active_buf: [8]u8
		seen := lc.Observed_Selection {
			catalog_revision = act.ex,
			active           = name_of(act.ea, active_buf[:]),
			generation       = u64(act.gen),
		}
		s.status = "ok" if lc.selection_current(&s.catalog, seen) else "stale"
		return true
	case "create": op = .Create
	case "switch": op = .Switch
	case "remove": op = .Remove
	case:
		return false
	}
	name_buf, expected_buf: [8]u8
	input := lc.Catalog_Input {
		op                = op,
		expected_revision = act.ex,
		expected_profile  = name_of(act.ea, expected_buf[:]),
		name              = name_of(act.name, name_buf[:]),
	}
	next: lc.Catalog
	r := lc.decide_catalog(&s.catalog, input, u64(act.name), &next)
	if r == .None {s.catalog = next}
	s.status = status_name(r)
	return true
}

id_of :: proc(name: ^lc.Profile_Name) -> i64 {
	text := lc.name_string(name)
	if text == lc.CATALOG_DEFAULT_PROFILE {return 1}
	if len(text) != 4 || text[0] != 'p' {return -1}
	return i64(text[1] - '0') * 100 + i64(text[2] - '0') * 10 + i64(text[3] - '0')
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "rev", e.rev, s.catalog.revision) && ok
	ok = q.check_field(diffs, "active", e.active, id_of(&s.catalog.active)) && ok
	ok = q.check_field(diffs, "count", i64(e.count), i64(s.catalog.count)) && ok
	default_generation: u64
	for i in 0 ..< s.catalog.count {
		if id_of(&s.catalog.members[i].name) == 1 {default_generation = s.catalog.members[i].generation}
	}
	ok = q.check_field(diffs, "dgen", e.dgen, i64(default_generation)) && ok
	for i in 0 ..< min(e.count, s.catalog.count) {
		have := id_of(&s.catalog.members[i].name)
		if have != e.members[i] {
			ok = q.check_field(diffs, "members", e.members[i], have) && ok
			break
		}
	}
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "profiles",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
