package main

// ITF replay runner for odin/runhost/profile_authority.qnt. It uses only
// exported APIs. Inspection runs runhost.model_inspect on a synthetic durable
// run. Authorization reads the manifest bytes of the same run and asks the
// strict decoder and the sealed fingerprints. PROFILE_FIXTURES names the
// directory holding fx1 .. fx6, each with `store` and `grant.txt`. A missing
// or unreadable fixture is a replay fault, never an expected refusal.

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import ms "../../../odin/modelswitch"
import runhost "../../../odin/runhost"

STATE_VARS := [?]string{"s", "inp"}
S_FIELDS := [?]string{"ok", "shown_default", "claude", "desired", "dispatched", "launch"}
INP_FIELDS := [?]string{"op", "fx", "grant"}

FIXTURES :: 6

Action :: struct {
	op:    string,
	fx:    i64,
	grant: i64,
}

// Model names are copied into fixed buffers, so no view outlives its source.
Name :: struct {
	n:     int,
	bytes: [64]u8,
}

Observed :: struct {
	ok:                                       bool,
	shown_default, claude, desired, dispatched, launch: Name,
}

Expected :: struct {
	ok:                                       bool,
	shown_default, claude, desired, dispatched, launch: string,
}

State :: struct {
	seen:        Observed,
	initialized: bool,
}

name_set :: proc(n: ^Name, s: string) -> bool {
	if len(s) > len(n.bytes) {
		return false
	}
	n.n = copy(n.bytes[:], s)
	return true
}

name_of :: proc(n: ^Name) -> string {
	return string(n.bytes[:n.n])
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, STATE_VARS[:]) or_return
	inp := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(inp, INP_FIELDS[:]) or_return
	act.op = q.expect_string(q.field_value(inp, "op")) or_return
	act.fx = q.expect_int(q.field_value(inp, "fx"), i64) or_return
	act.grant = q.expect_int(q.field_value(inp, "grant"), i64) or_return
	switch act.op {
	case "init":
		if act.fx != 0 || act.grant != 0 {
			return act, fault("init takes no inputs")
		}
	case "inspect", "authorize":
		if act.fx < 1 || act.fx > FIXTURES || act.grant < 0 || act.grant > 2 {
			return act, fault("input outside the model alphabet")
		}
	case:
		return act, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	st := q.expect_record(q.field_value(row, "s")) or_return
	q.require_exact_fields(st, S_FIELDS[:]) or_return
	e.ok = q.expect_bool(q.field_value(st, "ok")) or_return
	e.shown_default = q.expect_string(q.field_value(st, "shown_default")) or_return
	e.claude = q.expect_string(q.field_value(st, "claude")) or_return
	e.desired = q.expect_string(q.field_value(st, "desired")) or_return
	e.dispatched = q.expect_string(q.field_value(st, "dispatched")) or_return
	e.launch = q.expect_string(q.field_value(st, "launch")) or_return
	return
}

fixture_dir :: proc(fx: i64) -> (string, bool) {
	base := os.get_env("PROFILE_FIXTURES", context.temp_allocator)
	if len(base) == 0 {
		return "", false
	}
	return fmt.tprintf("%s/fx%d", base, fx), true
}

// Values read through the typed snapshot: the default, the Claude catalog
// entry and step `a`, desired and last dispatched.
collect :: proc(ctx: rawptr, snap: ^runhost.Model_Snapshot) -> bool {
	out := cast(^Observed)ctx
	def, ok := runhost.snapshot_default(snap)
	if !ok || !name_set(&out.shown_default, def.model) {
		return false
	}
	for i in 0 ..< runhost.snapshot_choice_count(snap) {
		choice, cok := runhost.snapshot_choice_at(snap, i)
		if !cok || (choice.profile == "claude" && !name_set(&out.claude, choice.model)) {
			return false
		}
	}
	for i in 0 ..< runhost.snapshot_step_count(snap) {
		step, sok := runhost.snapshot_step_at(snap, i)
		if !sok {
			return false
		}
		if step.step == "a" {
			if !step.has_last || !name_set(&out.desired, step.desired.model) ||
			   !name_set(&out.dispatched, step.last.model) {
				return false
			}
		}
	}
	out.ok = true
	return true
}

inspect :: proc(fx: i64) -> (out: Observed, ok: bool) {
	dir := fixture_dir(fx) or_return
	store := fmt.tprintf("%s/store", dir)
	if !runhost.model_inspect(store, u64(100 + fx), context.allocator, collect, &out) {
		return {}, false
	}
	return out, out.ok
}

// The grant file holds the workdir, then `id<TAB>executable<TAB>root` lines.
// Drift 1 changes the agy executable digest. Drift 2 moves the Claude root.
authorize :: proc(fx, drift: i64) -> (out: Observed, ok: bool) {
	dir := fixture_dir(fx) or_return
	path := fmt.tprintf("%s/store/h-%016x/model-manifest", dir, u64(100 + fx))
	data, derr := os.read_entire_file(path, context.temp_allocator)
	text, terr := os.read_entire_file(fmt.tprintf("%s/grant.txt", dir), context.temp_allocator)
	if derr != nil || terr != nil || len(data) == 0 {
		return {}, false
	}
	lines := strings.split_lines(strings.trim_space(string(text)), context.temp_allocator)
	if len(lines) != 1 + ms.MAX_PROFILES {
		return {}, false
	}
	grants: [ms.MAX_PROFILES]runhost.Profile_Grant
	for line, i in lines[1:] {
		fields := strings.split(line, "\t", context.temp_allocator)
		if len(fields) != 3 {
			return {}, false
		}
		id := ms.profile_parse(fields[0]) or_return
		exe, xerr := os.read_entire_file(fields[1], context.temp_allocator)
		if xerr != nil {
			return {}, false
		}
		g := runhost.Profile_Grant {
			id = id, executable = fields[1], working_dir = lines[0], private_root = fields[2],
		}
		ctx: sha2.Context_256
		sha2.init_256(&ctx)
		sha2.update(&ctx, exe)
		sha2.final(&ctx, g.exe_digest[:])
		if drift == 1 && id == .Agy {
			g.exe_digest[0] ~= 1
		}
		if drift == 2 && id == .Claude {
			g.private_root = fmt.tprintf("%s-moved", fields[2])
		}
		grants[i] = g
	}
	// From here on every failure is a refusal by production.
	m, dok := runhost.profile_manifest_decode(data)
	if !dok {
		return {}, true
	}
	// As a resume without --grant-model: each slot launches its sealed model.
	for i in 0 ..< int(m.catalog.count) {
		for &g in grants {
			if g.id == m.catalog.ids[i] {
				g.model, _ = runhost.profile_manifest_model(&m, i)
			}
		}
	}
	commitment := runhost.profile_manifest_commitment(data)
	binding, berr := os.read_entire_file(fmt.tprintf("%s/store/h-%016x/binding", dir, u64(100 + fx)), context.temp_allocator)
	if berr != nil || len(binding) != 232 {
		return {}, false
	}
	if string(binding[168:200]) != string(commitment[:]) {
		return {}, true
	}
	if !runhost.profile_manifest_authorizes(&m, m.catalog.default, grants[:]) {
		return {}, true
	}
	for i in 0 ..< int(m.catalog.count) {
		if m.catalog.ids[i] == .Claude {
			model, mok := runhost.profile_manifest_model(&m, i)
			if !mok || !name_set(&out.launch, model) {
				return {}, false
			}
		}
	}
	out.ok = true
	return out, true
}

apply_init :: proc(s: ^State, action: Action) -> bool {
	if action.op != "init" {
		return false
	}
	s^ = State{initialized = true}
	return true
}

apply_step :: proc(s: ^State, action: Action) -> bool {
	if !s.initialized {
		return false
	}
	seen: Observed
	ok: bool
	switch action.op {
	case "inspect":
		seen, ok = inspect(action.fx)
	case "authorize":
		seen, ok = authorize(action.fx, action.grant)
	}
	if !ok {
		return false
	}
	s.seen = seen
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "ok", e.ok, s.seen.ok)
	ok = q.check_field(diffs, "shown_default", e.shown_default, name_of(&s.seen.shown_default)) && ok
	ok = q.check_field(diffs, "claude", e.claude, name_of(&s.seen.claude)) && ok
	ok = q.check_field(diffs, "desired", e.desired, name_of(&s.seen.desired)) && ok
	ok = q.check_field(diffs, "dispatched", e.dispatched, name_of(&s.seen.dispatched)) && ok
	ok = q.check_field(diffs, "launch", e.launch, name_of(&s.seen.launch)) && ok
	return ok
}

action_name :: proc(a: Action) -> string {
	return a.op
}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name            = "profile-authority",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
	}
	os.exit(q.run_cli(driver))
}
