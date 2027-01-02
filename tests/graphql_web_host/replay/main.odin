package main

// ITF replay for tests/graphql_web_host/graphql.qnt. Every row decodes `inp`,
// runs the public production decisions in the order the host and the probe
// call them and compares every field of `s`.

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strconv"
import lw "../../../odin/localweb"
import wg "../../../odin/webgraphql"

PORT :: 4100
ENGINE_PROFILE :: "default"
OWN_TOKEN :: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
WRONG_TOKEN :: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
STALE_TOKEN :: "0000000000000000000000000000000000000000000000000000000000000000"
CSRF_TOKEN :: "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"
EXACT_REPLY :: `{"data":{"webProbe":{"port":4100,"instanceStore":false,"instances":null}}}`
OTHER_PORT_REPLY :: `{"data":{"webProbe":{"port":4101,"instanceStore":false,"instances":null}}}`
ERRORS_REPLY :: `{"data":{"webProbe":{"port":4100,"instanceStore":false,"instances":null}},"errors":[]}`
SURPLUS_REPLY :: EXACT_REPLY + "x"
REMOTE_RECORD :: `{"host":"10.0.0.1","pid":7,"port":4100,"probe_token":"` + OWN_TOKEN + `"}`

Runner :: struct {
	attempt:          lw.Graphql_Attempt,
	head_refusal:     string, // the HTTP code of an admission refusal
	sent, dispatched: bool,
}

fail :: proc(text: string, detail: string = "") -> ! {
	fmt.eprintln(text, detail)
	os.exit(1)
}

integer :: proc(obj: json.Object, key: string) -> int {
	#partial switch v in obj[key] {
	case json.Object:
		digits, ok := v["#bigint"].(json.String)
		if ok {
			value, parsed := strconv.parse_int(digits)
			if parsed {return value}
		}
	case json.Integer:
		return int(v)
	}
	fail("DECODE integer", key)
}

text :: proc(obj: json.Object, key: string) -> string {
	v, ok := obj[key].(json.String)
	if !ok {fail("DECODE string", key)}
	return v
}

flag :: proc(obj: json.Object, key: string) -> bool {
	v, ok := obj[key].(json.Boolean)
	if !ok {fail("DECODE boolean", key)}
	return v
}

object :: proc(value: json.Value, what: string) -> json.Object {
	v, ok := value.(json.Object)
	if !ok {fail("DECODE object", what)}
	return v
}

admit_head :: proc(run: ^Runner, inp: json.Object) {
	headers: [6]lw.Header
	headers[0] = {"Host", "127.0.0.1:4100"}
	headers[1] = {"Content-Type", "application/json"}
	count := 2
	switch text(inp, "bearer") {
	case "own": headers[count], count = {"Authorization", "Bearer " + OWN_TOKEN}, count + 1
	case "wrong": headers[count], count = {"Authorization", "Bearer " + WRONG_TOKEN}, count + 1
	case "stale": headers[count], count = {"Authorization", "Bearer " + STALE_TOKEN}, count + 1
	case "none":
	case: fail("DECODE bearer")
	}
	origin := ""
	switch text(inp, "origin") {
	case "own": origin = "http://127.0.0.1:4100"
	case "foreign": origin = "http://example.test"
	case "none":
	case: fail("DECODE origin")
	}
	if origin != "" {
		headers[count], count = {"Origin", origin}, count + 1
		headers[count], count = {"X-Noko-CSRF", CSRF_TOKEN}, count + 1
	}
	target := text(inp, "target")
	announced := u64(integer(inp, "announced"))
	scratch: [256]u8
	gate := lw.Gate{port = PORT, csrf = CSRF_TOKEN, peer_loopback = true}
	_, reject := lw.admit(gate, "POST", target, headers[:count], announced, scratch[:])
	canonical := false
	if reject == .None {
		claimed: bool
		claimed, canonical = lw.graphql_target(target, scratch[:])
		if !claimed {fail("DECODE target", target)}
		if canonical {reject = lw.graphql_admit(headers[:count], ENGINE_PROFILE, OWN_TOKEN)}
	}
	if reject != .None {
		_, run.head_refusal = lw.reject_status(reject)
	} else if !canonical {
		run.head_refusal = "invalid_path"
	}
	_ = lw.graphql_head(&run.attempt, run.head_refusal == "", announced, lw.graphql_cap(integer(inp, "engine")))
}

step :: proc(run: ^Runner, inp: json.Object) {
	switch text(inp, "op") {
	case "head": admit_head(run, inp)
	case "body": _ = lw.graphql_receive(&run.attempt, u64(integer(inp, "bytes")))
	case "dispatch":
		if lw.graphql_dispatch(&run.attempt, flag(inp, "complete"), flag(inp, "live")) {run.dispatched = true}
	case "read": _ = lw.graphql_read(&run.attempt, flag(inp, "granted"))
	case "send":
		buf: [lw.RECORD_BUF]u8
		record := lw.render_record(buf[:], 7, PORT, OWN_TOKEN)
		switch text(inp, "record") {
		case "loopback":
		case "remote": record = REMOTE_RECORD
		case: fail("DECODE record")
		}
		_, _, safe := lw.parse_probe_record(transmute([]u8)record)
		if lw.graphql_send(&run.attempt, safe) {run.sent = true}
	case "reply":
		body := ""
		switch text(inp, "reply") {
		case "exact": body = EXACT_REPLY
		case "wrongPort": body = OTHER_PORT_REPLY
		case "errors": body = ERRORS_REPLY
		case "surplus": body = SURPLUS_REPLY
		case: fail("DECODE reply")
		}
		_ = lw.graphql_reply(&run.attempt, wg.probe_valid(body, PORT))
	case:
		fail("DECODE op")
	}
}

phase_name :: proc(phase: lw.Graphql_Phase) -> string {
	switch phase {
	case .Start: return "start"
	case .Receiving: return "receiving"
	case .Dispatched: return "dispatched"
	case .Sending: return "sending"
	case .Succeeded: return "succeeded"
	case .Refused: return "refused"
	}
	return ""
}

refusal_name :: proc(run: ^Runner) -> string {
	switch run.attempt.refusal {
	case .None: return "none"
	case .Admission: return run.head_refusal
	case .Too_Large: return "too_large"
	case .Incomplete: return "incomplete"
	case .Stale: return "stale"
	case .Unsafe_Target: return "unsafe_target"
	case .Bad_Reply: return "bad_reply"
	}
	return ""
}

compare :: proc(run: ^Runner, want: json.Object, path: string, row: int) {
	success := run.attempt.phase == .Succeeded
	same :=
		phase_name(run.attempt.phase) == text(want, "phase") &&
		refusal_name(run) == text(want, "refusal") &&
		run.sent == flag(want, "sent") &&
		run.dispatched == flag(want, "dispatched") &&
		int(run.attempt.reads) == integer(want, "reads") &&
		success == flag(want, "success")
	if !same {
		fmt.eprintfln("MISMATCH %s row %d: phase=%s refusal=%s sent=%v dispatched=%v reads=%d", path, row, phase_name(run.attempt.phase), refusal_name(run), run.sent, run.dispatched, run.attempt.reads)
		os.exit(1)
	}
}

replay :: proc(path: string) {
	data, read_err := os.read_entire_file(path, context.allocator)
	if read_err != nil {fail("DECODE read", path)}
	defer delete(data)
	value, parse_err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if parse_err != .None {fail("DECODE json", path)}
	defer json.destroy_value(value)
	states, ok := object(value, "trace")["states"].(json.Array)
	if !ok || len(states) < 2 {fail("DECODE states", path)}
	run: Runner
	for state, row in states {
		fields := object(state, "state")
		if row > 0 {step(&run, object(fields["inp"], "inp"))}
		compare(&run, object(fields["s"], "s"), path, row)
	}
}

main :: proc() {
	if len(os.args) < 2 {fail("usage: replay TRACE...")}
	for path in os.args[1:] {replay(path)}
	fmt.println("replayed", len(os.args) - 1)
}
