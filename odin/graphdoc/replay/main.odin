package main

// ITF replay of odin/graphdoc/graphdoc.qnt through the public odin/graphdoc
// package. Each step calls grant_decide, call_open, call_submit or call_close.
// Observables come from production and from a counting reader. Expected fields
// are only compared. GRAPHDOC_FIXTURE names a private synthetic workflow file.
//
// -define:GRAPHDOC_MUTANT=name seeds one defect (see mutant.odin). A correct
// trace must then diverge.

import "core:mem"
import "core:os"
import "core:sys/posix"
import q "../../../vendor/raven/quint-odin"
import gql "../../../vendor/odin-graphql/graphql"
import graphdoc ".."
import ss "../../sessionstatus"

FIELDS := [?]string{"op", "arg", "grant", "doc", "wanted", "admitted", "attempts", "reads", "outcome", "stage"}

Op :: enum u8 {
	Init,
	Grant,
	Select,
	Submit,
	Finish,
}

Action :: struct {
	op:     Op,
	arg:    string, // a member of a closed alphabet, never trace bytes
	wanted: string,
}

Expected :: struct {
	grant, outcome, stage: string,
	admitted:              bool,
	attempts, reads:       int,
}

State :: struct {
	call:      graphdoc.Call,
	grant:     string,
	doc:       string,
	wanted:    string,
	outcome:   string,
	stage:     string,
	admitted:  bool,
	fail_read: bool,
	reads:     int, // reader calls, or file resolver dispatches
}

fault :: proc(detail: string) -> q.Decode_Error {
	return q.Decode_Fault{.Type_Mismatch, detail, 0}
}

// The matching literal of the alphabet, so no trace string survives decoding.
closed :: proc(value: string, alphabet: []string) -> (string, q.Decode_Error) {
	for word in alphabet {
		if word == value { return word, nil }
	}
	return "", fault("value outside the model alphabet")
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (v: Action, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	op := q.expect_string(q.field_value(row, "op")) or_return
	arg := q.expect_string(q.field_value(row, "arg")) or_return
	wanted := q.expect_string(q.field_value(row, "wanted")) or_return
	v.wanted = closed(wanted, {"", "A", "B", "C"}) or_return
	switch op {
	case "init":
		v.op = .Init
		v.arg = closed(arg, {""}) or_return
	case "grant":
		v.op = .Grant
		v.arg = closed(arg, {"file", "runtime", "mixed", "partial", "none"}) or_return
	case "select":
		v.op = .Select
		v.arg = closed(arg, {"anon", "named", "two", "mutation", "repeat"}) or_return
	case "submit":
		v.op = .Submit
		v.arg = closed(arg, {"ok", "fail"}) or_return
	case "finish":
		v.op = .Finish
		v.arg = closed(arg, {""}) or_return
	case:
		return v, fault("unknown op")
	}
	return
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (v: Expected, err: q.Decode_Error) {
	q.require_exact_fields(row, FIELDS[:]) or_return
	v.grant = q.expect_string(q.field_value(row, "grant")) or_return
	v.outcome = q.expect_string(q.field_value(row, "outcome")) or_return
	v.stage = q.expect_string(q.field_value(row, "stage")) or_return
	v.admitted = q.expect_bool(q.field_value(row, "admitted")) or_return
	v.attempts = q.expect_int(q.field_value(row, "attempts"), int) or_return
	v.reads = q.expect_int(q.field_value(row, "reads"), int) or_return
	return
}

read_status :: proc(ctx: rawptr, root: string, id: u64) -> (ss.Session_Status, bool) {
	s := cast(^State)ctx
	s.reads += 1
	return ss.Session_Status{session_id = id, revision = 1}, !s.fail_read
}

document_of :: proc(grant, doc: string) -> string {
	runtime := grant == "runtime"
	switch doc {
	case "anon":
		return `{ sessionStatus { revision } }` if runtime else `{ metadata { nodeCount } }`
	case "named":
		return `query A { sessionStatus { revision } }` if runtime else `query A { metadata { nodeCount } }`
	case "two":
		return `query A { sessionStatus { revision } } query B { sessionStatus { sessionId } }` if runtime else `query A { metadata { nodeCount } } query B { metadata { stepCount } }`
	case "mutation":
		return `mutation A { sessionStatus { revision } }` if runtime else `mutation A { metadata { nodeCount } }`
	case "repeat":
		return `{ sessionStatus { revision } sessionStatus { revision } }` if runtime else `{ metadata { nodeCount } metadata { nodeCount } }`
	}
	return ""
}

request_of :: proc(s: ^State) -> graphdoc.Request {
	request := graphdoc.Request{document = document_of(s.grant, s.doc)}
	if s.wanted != "" { request.operation_name = s.wanted }
	return request
}

target_of :: proc(s: ^State, profile: graphdoc.Grant) -> graphdoc.Target {
	if profile == .File {
		return graphdoc.File_Target{path = string(posix.getenv("GRAPHDOC_FIXTURE"))}
	}
	return graphdoc.Runtime_Target{root = "/synthetic", session_id = 7, read = read_status, read_ctx = s}
}

// Production's answer to one attempt, as a model outcome.
submit_once :: proc(s: ^State, request: graphdoc.Request) -> (string, bool) {
	response, err := graphdoc.call_submit(&s.call, request)
	#partial switch err {
	case .None:
	case .Invalid_Target: return "noGrant", true
	case .Attempt_Spent:  return "spent", true
	case:                 return "", false
	}
	defer gql.destroy_response(&response, context.allocator)
	switch response.outcome {
	case .Data:     return "data", true
	case .Failed:   return "failed", true
	case .Rejected: return "selection" if response.code == .Operation_Selection else "rejected", true
	case .Partial:  return "partial", true
	}
	return "", false
}

apply_grant :: proc(s: ^State, kind: string) -> bool {
	has_file := kind == "file" || kind == "mixed"
	has_runtime := kind == "runtime" || kind == "mixed" || kind == "partial"
	has_store := kind == "runtime" || kind == "mixed"
	decided := decide_grant(has_file, has_runtime, has_store)
	if decided == .Invalid {
		s.grant = "invalid"
		return true
	}
	s.grant = "file" if decided == .File else "runtime"
	s.stage = "open"
	return graphdoc.call_open(&s.call, target_of(s, decided), context.allocator) == .None
}

apply_init :: proc(s: ^State, a: Action) -> bool {
	if a.op != .Init { return false }
	graphdoc.call_close(&s.call)
	s^ = {grant = "none", doc = "none", outcome = "none", stage = "idle"}
	return true
}

apply_step :: proc(s: ^State, a: Action) -> bool {
	switch a.op {
	case .Init:
		return false
	case .Grant:
		return apply_grant(s, a.arg)
	case .Select:
		s.doc, s.wanted = a.arg, a.wanted
	case .Submit:
		s.fail_read = a.arg == "fail"
		outcome, ok := submit_step(s, request_of(s))
		if !ok { return false }
		s.outcome = outcome
		observed := graphdoc.call_observe(&s.call)
		s.admitted = observed.admitted
		if s.grant == "file" && observed.phase != .Closed { s.reads = observed.dispatches }
	case .Finish:
		graphdoc.call_close(&s.call)
		s.stage = "done"
		s.admitted = false
	}
	return true
}

compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
	ok := q.check_field(diffs, "grant", e.grant, s.grant)
	ok = q.check_field(diffs, "admitted", e.admitted, s.admitted) && ok
	ok = q.check_field(diffs, "attempts", e.attempts, int(graphdoc.call_observe(&s.call).attempts)) && ok
	ok = q.check_field(diffs, "reads", e.reads, s.reads) && ok
	ok = q.check_field(diffs, "outcome", e.outcome, s.outcome) && ok
	return q.check_field(diffs, "stage", e.stage, s.stage) && ok
}

cleanup :: proc(s: ^State) {
	graphdoc.call_close(&s.call)
}

action_name :: proc(a: Action) -> string {
	switch a.op {
	case .Init:   return "init"
	case .Grant:  return "grant"
	case .Select: return "select"
	case .Submit: return "submit"
	case .Finish: return "finish"
	}
	return "?"
}

main :: proc() {
	if posix.getenv("GRAPHDOC_FIXTURE") == nil { os.exit(2) }
	driver := q.Driver(State, Expected, Action) {
		name            = "graphdoc",
		decode_action   = decode_action,
		decode_expected = decode_expected,
		apply_init      = apply_init,
		apply_step      = apply_step,
		compare         = compare,
		action_name     = action_name,
		cleanup         = cleanup,
	}
	os.exit(q.run_cli(driver))
}
