// Replays Quint traces of ../model.qnt through the public production command.
// Only action inputs drive it. MANIFEST_MUTANT builds distort one input or
// observation that the clean traces must reject.
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import q "../../../vendor/raven/quint-odin"
import cli "../../../odin/pkgcli"

MUTANT :: #config(MANIFEST_MUTANT, "")

INTEGRITY :: `"integrity":{"algorithm":"sha256","format":"noko-pkg-sha256-v1","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}`
NAME :: `{"name":"subject","version":"1",`
PIN :: `"dependencies":[{"packageId":"dep","plugins":[{"name":"native","version":"1","executionKind":"native-bundle"}]}]`
SELF_PIN :: `"dependencies":[{"packageId":"subject","plugins":[{"name":"native","version":"1","executionKind":"native-bundle"}]}]`

Action :: struct {
	op:               string,
	argv, leaf, body: int,
	exe, json:        bool,
}

Observed :: struct {
	stage, src, out, why: string,
	reads, code:          int,
}

Expected :: struct {
	using state: Observed,
	status:      string,
}

Replay_State :: struct {
	using state: Observed,
	status:      string,
	started:     bool,
}

Files :: struct {
	reads: int,
	body:  int,
}

steps, runs: int

num :: proc(r: q.Record, field: string) -> (int, q.Decode_Error) {
	return q.expect_int(q.field_value(r, field), int)
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, {"cur", "inp", "status"}) or_return
	r := q.expect_record(q.field_value(row, "inp")) or_return
	q.require_exact_fields(r, {"op", "argv", "leaf", "body", "exe", "json"}) or_return
	v.op = q.expect_string(q.field_value(r, "op")) or_return
	v.argv = num(r, "argv") or_return
	v.leaf = num(r, "leaf") or_return
	v.body = num(r, "body") or_return
	v.exe = q.expect_bool(q.field_value(r, "exe")) or_return
	v.json = q.expect_bool(q.field_value(r, "json")) or_return
	return v, nil
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
	r := q.expect_record(q.field_value(row, "cur")) or_return
	q.require_exact_fields(r, {"stage", "src", "reads", "code", "out", "why"}) or_return
	e.stage = q.expect_string(q.field_value(r, "stage")) or_return
	e.src = q.expect_string(q.field_value(r, "src")) or_return
	e.out = q.expect_string(q.field_value(r, "out")) or_return
	e.why = q.expect_string(q.field_value(r, "why")) or_return
	e.reads = num(r, "reads") or_return
	e.code = num(r, "code") or_return
	e.status = q.expect_string(q.field_value(row, "status")) or_return
	return e, nil
}

apply_init :: proc(s: ^Replay_State, a: Action) -> bool {
	if a.op != "init_state" {return false}
	runs += 1
	s^ = {state = {stage = "Idle", src = "Noko"}, status = "Idle", started = true}
	return true
}

manifest :: proc(body: int) -> (string, bool) {
	b := body
	when MUTANT == "pin" {
		if b == 3 {b = 1}
	}
	when MUTANT == "precedence" {
		if b == 4 {b = 6}
	}
	switch b {
	case 1: return NAME + INTEGRITY + `}`, true
	case 2: return `{"name":"subject"}`, true
	case 3: return NAME + INTEGRITY + `,` + PIN + `}`, true
	case 4: return `{"name":"subject","version":"1","extra":1,"integrity":{}}`, true
	case 5: return NAME + INTEGRITY + `,` + SELF_PIN + `}`, true
	case 6: return NAME + `"integrity":{"format":"noko-pkg-sha256-v1","digest":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}`, true
	}
	return "", false
}

read_memory :: proc(data: rawptr, path: string) -> (bytes: []u8, problem: string) {
	files := (^Files)(data)
	files.reads += 1
	body, present := manifest(files.body)
	if !present {return nil, "No such file or directory (os error 2)"}
	return transmute([]u8)strings.clone(body), ""
}

// Exact production text to model token. Anything else is visible as "other".
reason_token :: proc(err: string) -> string {
	switch err {
	case "": return ""
	case "missing manifest path\n": return "missing_path"
	case "invalid manifest arguments\n": return "extra_operand"
	case "invalid output format\n": return "bad_output"
	case "unsupported option --bogus\n": return "unknown_option"
	case "--session-store has been removed; configure paths in ~/.config/noko/config.toml and use DB-backed workflow commands\n":
		return "removed_option"
	case "No such file or directory (os error 2)\n": return "os2"
	case "INVALID_MANIFEST: missing package version\n": return "missing_version"
	case "INVALID_MANIFEST: unsupported key \"extra\" at /\n": return "unsupported_key"
	case "INVALID_MANIFEST: invalid dependency package ID\n": return "self_dependency"
	case "INVALID_MANIFEST: missing integrity algorithm\n": return "missing_algorithm"
	case "D20: legacy native-bundle execution is unsupported; migrate to noko-plugin.toml\n": return "d20"
	}
	return "other"
}

apply_step :: proc(s: ^Replay_State, a: Action) -> bool {
	if !s.started || a.op != "validate" {return false}
	steps += 1
	names := [4]string{"riela-package.json", "noko-package.json", "Riela-package.json", "x-riela-package.json"}
	if a.leaf < 0 || a.leaf >= len(names) {return false}
	leaf := names[a.leaf]
	when MUTANT == "basename" {
		if a.leaf == 2 {leaf = names[0]}
	}
	args := make([dynamic]string, context.temp_allocator)
	switch a.argv {
	case 0: append(&args, leaf)
	case 1:
	case 2: append(&args, leaf, "second")
	case 3: append(&args, leaf, "--output", "yaml")
	case 4: append(&args, "--bogus", leaf)
	case 5: append(&args, "--session-store", leaf)
	case: return false
	}
	executable := a.exe
	when MUTANT == "switch" {executable = !executable}
	if executable {append(&args, "--executable")}
	json := a.json
	when MUTANT == "output" {json = !json}
	// A bad output value must stay the first error.
	if a.argv != 3 {append(&args, "--output", "json" if json else "text")}

	files := Files{body = a.body}
	result := cli.workflow_execute(args[:], "/model", {&files, read_memory})
	defer cli.outcome_destroy(&result.streams)
	switch result.stage {
	case .Parse: s.stage = "Parse"
	case .Read: s.stage = "Read"
	case .Decode: s.stage = "Decode"
	case .Execution: s.stage = "Execution"
	case .Done: s.stage = "Done"
	}
	s.src = "Riela" if result.source == .Riela else "Noko"
	s.reads = files.reads
	s.code = result.streams.code
	switch result.streams.out {
	case "": s.out = ""
	case "{\"valid\":true}\n": s.out = "json"
	case "manifest is valid\n": s.out = "text"
	case: s.out = "other"
	}
	s.why = reason_token(result.streams.err)
	s.status = s.stage
	return true
}

compare :: proc(s: ^Replay_State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "status", e.status, s.status)
	ok = q.check_field(diffs, "stage", e.stage, s.stage) && ok
	ok = q.check_field(diffs, "src", e.src, s.src) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	ok = q.check_field(diffs, "code", e.code, s.code) && ok
	ok = q.check_field(diffs, "out", e.out, s.out) && ok
	ok = q.check_field(diffs, "why", e.why, s.why) && ok
	return ok
}

action_name :: proc(a: Action) -> string {return a.op}

cleanup :: proc(s: ^Replay_State) {
	s^ = {}
}

main :: proc() {
	driver := q.Driver(Replay_State, Expected, Action) {
		name = "workflow_manifest", decode_action = decode_action, decode_expected = decode_expected,
		apply_init = apply_init, apply_step = apply_step, compare = compare,
		action_name = action_name, cleanup = cleanup,
	}
	if code := q.run_cli(driver); code != 0 {os.exit(code)}
	if runs == 0 || steps == 0 {
		fmt.eprintln("no replayed steps")
		os.exit(1)
	}
}
