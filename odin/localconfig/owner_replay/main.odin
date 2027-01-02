package main

// ITF replay of odin/localconfig/owner.qnt through the public fence and the
// public shared transitions. Interruption is modeled as keeping or discarding
// the staged value. Native filesystem faults are covered by package tests.

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import ca "../../configadmin"
import lc ".."

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"rev", "active", "m1", "m2", "m3", "c1", "c2", "c3", "port", "status"}
INP_FIELDS := [?]string{"op", "kind", "ex", "ea", "n", "value"}
NAMES := [?]string{"", "default", "p002", "p003"}

Action :: struct {
	op, kind:       string,
	ex, ea, n, val: i64,
}

Expected :: struct {
	rev, active, c1, c2, c3, port: i64,
	m1, m2, m3:                    bool,
	status:                        string,
}

State :: struct {
	durable: ^lc.Shared,
	status:  string,
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.kind = q.expect_string(q.field_value(inp, "kind")) or_return
	act.ex = q.expect_int(q.field_value(inp, "ex"), i64) or_return
	act.ea = q.expect_int(q.field_value(inp, "ea"), i64) or_return
	act.n = q.expect_int(q.field_value(inp, "n"), i64) or_return
	act.val = q.expect_int(q.field_value(inp, "value"), i64) or_return
	if act.ea < 0 || act.ea > 3 || act.n < 0 || act.n > 3 {return act, fault("name outside the alphabet")}
	switch act.op {
	case "start", "write", "before", "after", "seed":
	case: return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.rev = q.expect_int(q.field_value(st, "rev"), i64) or_return
	e.active = q.expect_int(q.field_value(st, "active"), i64) or_return
	e.m1 = q.expect_bool(q.field_value(st, "m1")) or_return
	e.m2 = q.expect_bool(q.field_value(st, "m2")) or_return
	e.m3 = q.expect_bool(q.field_value(st, "m3")) or_return
	e.c1 = q.expect_int(q.field_value(st, "c1"), i64) or_return
	e.c2 = q.expect_int(q.field_value(st, "c2"), i64) or_return
	e.c3 = q.expect_int(q.field_value(st, "c3"), i64) or_return
	e.port = q.expect_int(q.field_value(st, "port"), i64) or_return
	e.status = q.expect_string(q.field_value(st, "status")) or_return
	return
}

apply_init :: proc(s: ^State, act: Action) -> bool {
	if act.op != "start" {return false}
	if s.durable != nil {free(s.durable)}
	s.durable = new(lc.Shared)
	name, ok := lc.profile_name(NAMES[1])
	if !ok {return false}
	s.durable.revision, s.durable.active, s.durable.count = 1, name, 1
	s.durable.members[0] = {name = name, settings = lc.initial_settings()}
	s.status = "ok"
	return true
}

change :: proc(state: ^lc.Shared, act: Action) -> lc.Owner_Outcome {
	switch act.kind {
	case "create": return lc.shared_create(state, NAMES[act.n], u64(act.n))
	case "switch": return lc.shared_switch(state, NAMES[act.n])
	case "remove": return lc.shared_remove(state, NAMES[act.n])
	}
	index, found := lc.shared_find(state, lc.name_string(&state.active))
	if !found {return .Io}
	settings, ok := lc.shared_project(state, index)
	if !ok {return .Io}
	switch act.kind {
	case "paint":
		settings.color = lc.Color(act.val)
	case "port":
		source := settings.admin
		record: ca.Record
		if !ca.decode(lc.admin_string(&source), &record) {return .Io}
		record.port = u16(act.val)
		buf: [ca.MAX_RECORD_BYTES]u8
		n, fits := ca.encode(&record, buf[:])
		if !fits || !lc.set_admin(&settings.admin, string(buf[:n])) {return .Io}
	case:
		return .Invalid
	}
	return lc.shared_store(state, index, &settings)
}

// The runner treats a leak as a failure.
release :: proc(s: ^State) {
	if s.durable != nil {free(s.durable)}
	s.durable = nil
}

apply_step :: proc(s: ^State, act: Action) -> bool {
	if s.durable == nil {return false}
	if act.op == "seed" {
		s.durable.revision, s.status = act.ex, "ok"
		return true
	}
	staged := new(lc.Shared)
	defer free(staged)
	staged^ = s.durable^
	outcome := lc.owner_fence(staged.revision, lc.name_string(&staged.active), act.ex, NAMES[act.ea], true)
	if outcome == .Admit {outcome = change(staged, act)}
	#partial switch outcome {
	case .Admit:
		s.status = "ok"
		if act.op == "before" {
			s.status = "io"
			return true
		}
		s.durable^ = staged^
		if act.op == "after" {s.status = "uncertain"}
	case .Conflict: s.status = "conflict"
	case .Exhausted: s.status = "exhausted"
	case .Invalid: s.status = "invalid"
	case: return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	state := s.durable
	active: i64
	members: [4]bool
	colors: [4]i64
	for name, id in NAMES {
		if id == 0 {continue}
		if lc.name_string(&state.active) == name {active = i64(id)}
		if index, found := lc.shared_find(state, name); found {
			members[id] = true
			colors[id] = i64(state.members[index].settings.color)
		}
	}
	ok := q.check_field(diffs, "rev", e.rev, state.revision)
	ok = q.check_field(diffs, "active", e.active, active) && ok
	ok = q.check_field(diffs, "m1", e.m1, members[1]) && ok
	ok = q.check_field(diffs, "m2", e.m2, members[2]) && ok
	ok = q.check_field(diffs, "m3", e.m3, members[3]) && ok
	ok = q.check_field(diffs, "c1", e.c1, colors[1]) && ok
	ok = q.check_field(diffs, "c2", e.c2, colors[2]) && ok
	ok = q.check_field(diffs, "c3", e.c3, colors[3]) && ok
	ok = q.check_field(diffs, "port", e.port, i64(state.port)) && ok
	ok = q.check_field(diffs, "status", e.status, s.status) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "owner",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = release,
	}
	os.exit(q.run_cli(driver))
}
