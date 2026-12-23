// Replays Quint traces of odin/pluginexec/model.qnt through decide_launch and
// decide_acquire. State is advanced from action inputs alone and compared
// after every step.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import px ".."
import reg "../../pluginregistry"

Action :: struct {
	op:      string,
	a, b, c: int,
}

Expected :: struct {
	installed, disabled, denied, ambiguous: bool,
	tier, drift, watermark:                 int,
	out:                                    string,
}

State :: struct {
	using facts: Expected,
	started:     bool,
}

steps, runs: int

num :: proc(r: q.Record, field: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), int)
}

flag :: proc(r: q.Record, field: string) -> (bool, q.Decode_Error) {
	return q.expect_bool(q.field_value(r, field))
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "a", "b", "c"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.a = num(r, "a") or_return
	v.b = num(r, "b") or_return
	v.c = num(r, "c") or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"installed", "tier", "disabled", "drift", "denied", "ambiguous", "watermark", "kind", "out", "req", "sig", "hooks", "prior", "had"}) or_return
	e.installed = flag(r, "installed") or_return
	e.disabled = flag(r, "disabled") or_return
	e.denied = flag(r, "denied") or_return
	e.ambiguous = flag(r, "ambiguous") or_return
	e.tier = num(r, "tier") or_return
	e.drift = num(r, "drift") or_return
	e.watermark = num(r, "watermark") or_return
	e.out = q.expect_string(q.field_value(r, "out")) or_return
	return e, nil
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" {return false}
	runs += 1
	s^ = {started = true}
	s.out = "None"
	return true
}

launch :: proc(s: ^State, required: int) -> string {
	if !s.installed {return "NotFound"}
	refusal := px.decide_launch({
		denied             = s.denied,
		disabled           = s.disabled,
		ambiguous          = s.ambiguous,
		manifest_digest_ok = s.drift != 1,
		manifest_id_ok     = s.drift != 2,
		binary_ok          = s.drift != 3,
		tiered             = s.tier >= 0,
		tier               = reg.Tier(max(s.tier, 0)),
		required           = reg.Tier(required),
	})
	// Enum names are string literals in the binary and need no allocation.
	name, _ := fmt.enum_value_to_string(refusal)
	return name
}

acquire :: proc(s: ^State, serial: int, signature_ok, hooks: bool) -> string {
	refusal := px.decide_acquire({
		installed     = s.installed,
		build_hooks   = hooks,
		signature_ok  = signature_ok,
		serial        = u64(serial),
		stored_serial = u64(s.watermark),
	})
	if refusal == .None {
		s.installed, s.tier, s.disabled, s.drift, s.ambiguous = true, 0, false, 0, false
		s.watermark = serial
	}
	name, _ := fmt.enum_value_to_string(refusal)
	return name
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	s.out = "None"
	switch a.op {
	case "install":
		s.installed, s.tier, s.disabled, s.drift, s.ambiguous = true, a.a, false, 0, false
	case "remove":
		s.installed = false
	case "tamper":
		s.drift = a.a
	case "deny":
		s.denied = a.a == 1
	case "disable":
		s.disabled = a.a == 1
	case "shadow":
		s.ambiguous = a.a == 1
	case "launch":
		s.out = launch(s, a.a)
	case "acquire":
		s.out = acquire(s, a.a, a.b == 1, a.c == 1)
	case:
		return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "out", e.out, s.out)
	ok = q.check_field(diffs, "installed", e.installed, s.installed) && ok
	ok = q.check_field(diffs, "disabled", e.disabled, s.disabled) && ok
	ok = q.check_field(diffs, "denied", e.denied, s.denied) && ok
	ok = q.check_field(diffs, "ambiguous", e.ambiguous, s.ambiguous) && ok
	ok = q.check_field(diffs, "tier", e.tier, s.tier) && ok
	ok = q.check_field(diffs, "drift", e.drift, s.drift) && ok
	ok = q.check_field(diffs, "watermark", e.watermark, s.watermark) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {s^ = {}}

main :: proc() {
	driver := q.Driver(State, Expected, Action) {
		name = "pluginexec", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 {os.exit(1)}
	fmt.printfln("pluginexec transitions=%d", steps)
}
