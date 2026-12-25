// Replays traces of step_grants.qnt against the production admission and seal
// of package stepgrant. The two versions of a permission are two fixed values,
// and "the same value" is the comparison of two production seals.
package main

import "core:fmt"
import "core:mem"
import "core:os"

import q "../../../vendor/raven/quint-odin"
import sg ".."

// The model's names, in one order with the authorities.
NAMES := [7]string{"agent", "command", "records", "plugin", "container", "git", "push"}
AUTHORITIES := [7]sg.Authority{.Agent, .Command, .Records, .Plugin, .Container, .Git, .Git_Push}

State :: struct {
	need, sealed_given, live, child: sg.Needs,
	sealed_alt: sg.Needs,
	stored: [32]u8,
	phase, started, verdict: string, // lifetime: literals of this file
	writes, last_writes: int,
}

Expected :: struct {
	need, sealed_given, sealed_alt, live, child: sg.Needs,
	phase, started, verdict: string, // lifetime: the step allocator
	writes, last_writes: int,
}

Action :: struct {
	op, auth: string, // lifetime: the step allocator
	given, alt: sg.Needs,
	safety: bool,
}

count, steps: int

bad :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

authority :: proc(name: string) -> (sg.Authority, bool) {
	for n, i in NAMES {
		if n == name {return AUTHORITIES[i], true}
	}
	return .Agent, false
}

name_of :: proc(name: string) -> (string, bool) {
	for n in NAMES {
		if n == name {return n, true}
	}
	return "", name == ""
}

needs :: proc(v: q.Value) -> (out: sg.Needs, err: q.Decode_Error) {
	items := q.expect_set(v) or_return
	for item in items {
		text := q.expect_string(item) or_return
		a, ok := authority(text)
		if !ok {return {}, bad("authority")}
		out += {a}
	}
	return out, nil
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "auth", "given", "alt", "safety"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.auth = q.expect_string(q.field_value(r, "auth")) or_return
	v.given = needs(q.field_value(r, "given")) or_return
	v.alt = needs(q.field_value(r, "alt")) or_return
	v.safety = q.expect_bool(q.field_value(r, "safety")) or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"need", "sealedGiven", "sealedAlt", "live", "child", "phase", "started", "writes",
	                           "lastWrites", "verdict"}) or_return
	e.need = needs(q.field_value(r, "need")) or_return
	e.sealed_given = needs(q.field_value(r, "sealedGiven")) or_return
	e.sealed_alt = needs(q.field_value(r, "sealedAlt")) or_return
	e.live = needs(q.field_value(r, "live")) or_return
	e.child = needs(q.field_value(r, "child")) or_return
	e.phase = q.expect_string(q.field_value(r, "phase")) or_return
	e.started = q.expect_string(q.field_value(r, "started")) or_return
	e.verdict = q.expect_string(q.field_value(r, "verdict")) or_return
	e.writes = q.expect_int(q.field_value(r, "writes"), int) or_return
	e.last_writes = q.expect_int(q.field_value(r, "lastWrites"), int) or_return
	return e, nil
}

// The production value of a permission set. A permission that is not given
// carries no data, as a canonical value requires.
sealed_value :: proc(given, alt: sg.Needs) -> ([32]u8, bool) {
	g := sg.Grant{given = given}
	if .Agent in given {
		g.agent = {"/bin/agent", "/w", "/h", "m1" if .Agent in alt else "m0"}
	}
	if .Command in given {g.command_dir = "/c1" if .Command in alt else "/c0"}
	if .Records in given {g.records_dir = "/r1" if .Records in alt else "/r0"}
	if .Plugin in given {g.plugin_dir = "/p1" if .Plugin in alt else "/p0"}
	if .Container in given {g.endpoint = "unix:///e1" if .Container in alt else "unix:///e0"}
	if .Git in given {g.repo = "/g1" if .Git in alt else "/g0"}
	return sg.seal(&g)
}

verdict_name :: proc(v: sg.Verdict) -> string {
	switch v {
	case .Granted: return "granted"
	case .Stop_Only: return "stop_only"
	case .Push_Refused: return "push_refused"
	case .Refused: return "refused"
	}
	return "?"
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != "init" || (count > 0 && steps == 0) {return false}
	// The row of the first state names the need; apply_init has no expected
	// value, so the first operation takes it from there.
	s^ = {phase = "new"}
	count += 1
	steps = 0
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	steps += 1
	switch a.op {
	case "restart":
		s^ = {phase = "new"}
	case "run":
		verdict := sg.admit_run(s.need, a.given)
		s.verdict, s.last_writes = verdict_name(verdict), s.writes
		if verdict != .Granted {
			s.phase = "refused"
			return true
		}
		value, ok := sealed_value(a.given, a.alt)
		if !ok {return false}
		s.stored, s.sealed_given, s.sealed_alt = value, a.given, a.alt
		s.live, s.phase = a.given, "running"
		s.writes += 1
	case "start", "childStart":
		auth, ok := authority(a.auth)
		text, known := name_of(a.auth)
		holder := s.live if a.op == "start" else s.child
		if !ok || !known || auth not_in holder {return false}
		s.started, s.verdict, s.last_writes = text, "", s.writes
		s.writes += 1
	case "crash":
		s.phase, s.live, s.child, s.started, s.verdict = "crashed", {}, {}, "", ""
	case "resume", "reconcile":
		same := false
		if a.given != {} {
			value, ok := sealed_value(a.given, a.alt)
			if !ok {return false}
			same = value == s.stored
		}
		verdict, live := sg.admit_resume(s.need, a.given, same, a.safety)
		s.verdict, s.last_writes = verdict_name(verdict), s.writes
		if verdict == .Granted || verdict == .Stop_Only {
			s.live = live
			s.phase = "settled" if a.safety else "running"
			s.writes += 1
		}
	case "call":
		child, ok := sg.narrow(s.live, a.given)
		s.verdict, s.last_writes = "granted" if ok else "refused", s.writes
		if ok {
			s.child = child
			s.writes += 1
		}
	case "finish":
		s.phase, s.live, s.child, s.started, s.verdict = "settled", {}, {}, "", ""
	case: return false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	// The need is an input of the model, chosen by init and restart.
	if s.phase == "new" && s.writes == 0 {s.need = e.need}
	ok := q.check_field(diffs, "need", e.need, s.need)
	ok = q.check_field(diffs, "sealedGiven", e.sealed_given, s.sealed_given) && ok
	ok = q.check_field(diffs, "sealedAlt", e.sealed_alt, s.sealed_alt) && ok
	ok = q.check_field(diffs, "live", e.live, s.live) && ok
	ok = q.check_field(diffs, "child", e.child, s.child) && ok
	ok = q.check_field(diffs, "phase", e.phase, s.phase) && ok
	ok = q.check_field(diffs, "started", e.started, s.started) && ok
	ok = q.check_field(diffs, "writes", e.writes, s.writes) && ok
	ok = q.check_field(diffs, "lastWrites", e.last_writes, s.last_writes) && ok
	ok = q.check_field(diffs, "verdict", e.verdict, s.verdict) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^State) {s^ = {}}

main :: proc() {
	driver := q.Driver(State, Expected, Action){
		name = "step-grants", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if count == 0 || steps == 0 {
		fmt.eprintln("no trace was replayed")
		os.exit(1)
	}
}
