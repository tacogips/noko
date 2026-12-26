// Replays Quint traces of odin/pluginexec/model.qnt through decide_launch,
// decide_acquire and decide_recovery. State is advanced from action inputs alone
// and compared after every step.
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
	intent, swapped:                        bool,
	iscope, iserial, pubd, seen:            int,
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
	q.require_exact_fields(r, {"installed", "tier", "disabled", "drift", "denied", "ambiguous", "watermark", "kind", "out", "req", "sig", "hooks", "prior", "had", "intent", "iscope", "iserial", "pubd", "swapped", "seen"}) or_return
	e.installed = flag(r, "installed") or_return
	e.intent = flag(r, "intent") or_return
	e.swapped = flag(r, "swapped") or_return
	e.seen = num(r, "seen") or_return
	e.iscope = num(r, "iscope") or_return
	e.iserial = num(r, "iserial") or_return
	e.pubd = num(r, "pubd") or_return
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

// The intent and the facts come from the inputs so far; only the decision is
// production code.
recover :: proc(s: ^State, looked: int, cleared, known: bool) -> string {
	if !s.intent {return "NoIntent"}
	DIGEST :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	OTHER :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
	intent := px.Serial_Intent {
		scope = s.iscope == 1 ? .User : .Project,
		registry_id = "local", plugin_id = "demo", version = "1.0.0", target = "any",
		archive_sha256 = DIGEST, serial = u64(s.iserial), root_path = "/store/installed/demo",
		manifest_sha256 = DIGEST, tree_sha256 = DIGEST,
	}
	facts := px.Recovery_Facts {
		scope = looked == 1 ? .User : .Project,
		state = .Absent,
		serial_known = known,
		recorded_serial = u64(s.watermark),
	}
	if s.pubd > 0 {
		facts.state = s.pubd == 2 ? .Confirmed : .Unconfirmed
		facts.root_path, facts.manifest_sha256 = intent.root_path, DIGEST
		facts.tree_sha256 = s.swapped ? OTHER : DIGEST
		// What was observed, spelled out here and never read from the intent.
		facts.release_known = s.seen != 0
		if facts.release_known {
			facts.release = {
				registry = s.seen == 2 ? "other" : "local",
				plugin = "demo", version = "1.0.0", target = "any",
				artifact_sha256 = s.seen == 3 ? OTHER : DIGEST,
			}
		}
	}
	decision, serial := px.decide_recovery(intent, facts)
	if decision == .Advance {s.watermark = int(serial)}
	// A confirmed publication is installed, whatever becomes of the intent.
	if decision == .Advance || decision == .Settled {s.installed = true}
	if cleared && (decision == .Advance || decision == .Settled || decision == .Abandoned) {s.intent = false}
	name, _ := fmt.enum_value_to_string(decision)
	return name
}

// The command run again: the production recovery, then the production
// admission over what it left.
retry :: proc(s: ^State, serial: int) -> string {
	switch recover(s, s.iscope, true, true) {
	case "Blocked", "Mismatch":
		return "Unresolved"
	}
	return acquire(s, serial, true, false)
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	if !s.started {return false}
	steps += 1
	s.out = "None"
	switch a.op {
	case "install":
		s.installed, s.tier, s.disabled, s.drift, s.ambiguous = true, a.a, false, 0, false
	case "remove":
		s.installed, s.pubd = false, 0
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
	case "begin":
		s.intent, s.iscope, s.iserial, s.pubd, s.swapped, s.seen = true, a.a, a.b, 0, false, 1
	case "publish":
		s.pubd = a.a == 1 ? 2 : 1
	case "sync":
		s.pubd = 2
	case "lose":
		s.pubd = 0
	case "swap":
		s.swapped = true
	case "identify":
		s.seen = a.a
	case "commit":
		s.watermark = max(s.watermark, s.iserial)
	case "recover":
		s.out = recover(s, a.a, a.b == 1, a.c == 1)
	case "retry":
		s.out = retry(s, a.a)
	case "intervene":
		s.watermark = max(s.watermark, a.a)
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
	ok = q.check_field(diffs, "intent", e.intent, s.intent) && ok
	ok = q.check_field(diffs, "swapped", e.swapped, s.swapped) && ok
	ok = q.check_field(diffs, "seen", e.seen, s.seen) && ok
	ok = q.check_field(diffs, "iscope", e.iscope, s.iscope) && ok
	ok = q.check_field(diffs, "iserial", e.iserial, s.iserial) && ok
	ok = q.check_field(diffs, "pubd", e.pubd, s.pubd) && ok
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
