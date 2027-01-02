#+test
#+build darwin
package main

// Host tests of the public session mutations with a counting read and the
// counting owner of the control tests. The store root does not exist.

import "core:mem"
import "core:strings"
import "core:testing"
import cs "../../controlsession"
import runhost "../../runhost"
import rs "../../runtimesession"
import sm "../../sessionmutations"
import gql "../../../vendor/odin-graphql/graphql"

// The first read answers before the write and the second is the readback.
@(private = "file")
Fake_Read :: struct {
	calls:         int,
	before, after: sm.Observation,
}

@(private = "file")
fake_read :: proc(ctx: rawptr) -> sm.Observation {
	f := cast(^Fake_Read)ctx
	f.calls += 1
	return f.before if f.calls == 1 else f.after
}

@(private = "file")
head :: proc(revision: u64, outcome: sm.Head_Outcome, parent: u64 = 0, root: u64 = 7) -> sm.Observation {
	return {status = .Confirmed, revision = revision, outcome = outcome, parent = parent, root = root}
}

@(private = "file")
session_tail :: proc(allow: string, question := false) -> []string {
	tail := make([dynamic]string, context.temp_allocator)
	append(&tail, "--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", allow, "--if-revision", "12", "--workflow-id", "wf-1")
	if question {
		append(&tail, "--question-id", CONTROL_Q)
		grant := CONTROL_GRANT
		append(&tail, ..grant[:])
	}
	return tail[:]
}

@(private = "file")
session_host :: proc(t: ^testing.T, allow: string, read: ^Fake_Read, owner: ^Fake_Run, question := false) -> ^Session_Mutation_Host {
	host := new(Session_Mutation_Host, context.temp_allocator)
	opts, help, ok := control_serve_parse(session_tail(allow, question))
	testing.expect(t, ok && !help && opts.session, allow)
	testing.expect(t, session_mutation_init(host, opts, fake_read, read, fake_run, owner))
	testing.expect(t, session_mutation_mount_ok(rawptr(host)), "the pinned engine must accept the schema")
	session := &host.serve.server.session
	testing.expect(t, rs.rs_prepare(session, true) && rs.rs_bind(session, true))
	testing.expect(t, rs.rs_begin(session) && rs.rs_identify(session, true))
	return host
}

@(private = "file")
session_body :: proc(document: string) -> []byte {
	return transmute([]byte)strings.concatenate({`{"query":"`, document, `"}`}, context.temp_allocator)
}

@(private = "file")
session_send :: proc(host: ^Session_Mutation_Host, document: string) -> (string, gql.Outcome) {
	response, err := session_mutation_execute_proc(rawptr(host), control_principal(&host.serve.server), session_body(document), control_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

@(private = "file")
PAYLOAD :: `{ result { accepted status diagnostics } sessionId status lineage { sessionId parentSessionId rootSessionId entryMode sourceStepId } }`
@(private = "file")
STOP_DOC :: `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) ` + PAYLOAD + ` }`
@(private = "file")
RESUME_SESSION_DOC :: `mutation { resumeSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) ` + PAYLOAD + ` }`
@(private = "file")
EMPTY_DOC :: `mutation { continueSession(input: {workflowId: \"wf-1\", sessionId: \"7\", input: {}}) { accepted status diagnostics } }`
@(private = "file")
ANSWER_DOC :: `mutation { continueSession(input: {workflowId: \"wf-1\", sessionId: \"7\", input: {answer: false}}) { accepted status diagnostics } }`

@(private = "file")
refusal :: proc(field, code: string) -> string {
	return strings.concatenate({`{"data":null,"errors":[{"message":"Session mutation refused","path":["`, field, `"],"extensions":{"code":"`, code, `"}}]}`}, context.temp_allocator)
}

@(test)
session_parse_accepts_only_the_exact_session_forms :: proc(t: ^testing.T) {
	stop, _, stop_ok := control_serve_parse(session_tail(SESSION_STOP_FIELD))
	testing.expect(t, stop_ok && stop.verb == .Stop && stop.req.op == runhost.Operation.Cancel)
	empty, _, empty_ok := control_serve_parse(session_tail(SESSION_CONTINUE_FIELD))
	testing.expect(t, empty_ok && empty.verb == .Continue && empty.req.op == runhost.Operation.Resume)
	answer, _, answer_ok := control_serve_parse(session_tail(SESSION_CONTINUE_FIELD, true))
	testing.expect(t, answer_ok && answer.req.op == runhost.Operation.Continue && answer.question == CONTROL_Q)
	base := session_tail(SESSION_STOP_FIELD)
	bad := [][]string {
		base[:9],
		base[:10],
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", SESSION_STOP_FIELD, "--if-revision", "12", "--workflow-id", "bad id"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", SESSION_STOP_FIELD, "--if-revision", "12", "--workflow-id", "wf-1", "--authorize-launch"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", SESSION_RESUME_FIELD, "--if-revision", "12", "--workflow-id", "wf-1", "--workflow-id", "wf-2"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", SESSION_RESUME_FIELD, "--if-revision", "12", "--workflow-id", "wf-1", "--question-id", CONTROL_Q},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", SESSION_CONTINUE_FIELD, "--if-revision", "12", "--workflow-id", "wf-1", "--question-id", CONTROL_Q},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", SESSION_CONTINUE_FIELD, "--if-revision", "12", "--workflow-id", "wf-1", "--question-id"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "cancel", "--if-revision", "12", "--workflow-id", "wf-1"},
	}
	for tail in bad {
		_, _, accepted := control_serve_parse(tail)
		testing.expect(t, !accepted, strings.join(tail, " ", context.temp_allocator))
	}
}

@(test)
session_stop_fills_every_selected_field :: proc(t: ^testing.T) {
	read := Fake_Read{before = head(12, .Pending, 3, 2), after = head(13, .Cancelled, 3, 2)}
	owner := Fake_Run{outcome = .Confirmed, revision = 13, admit = true}
	// The fake owner reports a terminal view through this wrapper.
	host := session_host(t, SESSION_STOP_FIELD, &read, &owner)
	host.serve.server.run = terminal_run
	text, outcome := session_send(host, STOP_DOC)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"stopSession":{"result":{"accepted":true,"status":"found","diagnostics":[]},"sessionId":"7","status":"cancelled","lineage":{"sessionId":"7","parentSessionId":"3","rootSessionId":"2","entryMode":"resume","sourceStepId":null}}}}`)
	testing.expect_value(t, read.calls, 2)
	testing.expect_value(t, owner.calls, 1)
	testing.expect_value(t, owner.op, runhost.Operation.Cancel)
	testing.expect_value(t, host.serve.server.ctl.replies, u8(1))
	testing.expect(t, cs.cs_invariant(&host.serve.server.ctl))
}

@(private = "file")
terminal_run :: proc(ctx: rawptr, req: runhost.Request, guard: ^runhost.Control_Guard) -> runhost.Control_Result {
	result := fake_run(ctx, req, guard)
	result.terminal = true
	return result
}

@(test)
session_parked_resume_and_both_answers_settle_once :: proc(t: ^testing.T) {
	read := Fake_Read{before = head(12, .Pending), after = head(12, .Pending)}
	owner := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
	host := session_host(t, SESSION_RESUME_FIELD, &read, &owner)
	text, outcome := session_send(host, RESUME_SESSION_DOC)
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, `{"data":{"resumeSession":{"result":{"accepted":true,"status":"found","diagnostics":[]},"sessionId":"7","status":"running","lineage":{"sessionId":"7","parentSessionId":null,"rootSessionId":"7","entryMode":"resume","sourceStepId":null}}}}`)
	// A second request on the spent generation writes nothing.
	_, second := session_send(host, RESUME_SESSION_DOC)
	testing.expect(t, second != .Data)
	testing.expect_value(t, owner.calls, 1)

	for answer in ([]bool{true, false}) {
		answered := Fake_Read{before = head(12, .Pending), after = head(14, .Pending)}
		writer := Fake_Run{outcome = .Confirmed, revision = 14, admit = true}
		bound := session_host(t, SESSION_CONTINUE_FIELD, &answered, &writer, question = true)
		document := strings.concatenate({`mutation { ...F } fragment F on Mutation { continueSession(input: {workflowId: \"wf-1\", sessionId: \"7\", input: {answer: `, "true" if answer else "false", `}}) { status accepted } }`}, context.temp_allocator)
		reply, got := session_send(bound, document)
		testing.expect_value(t, got, gql.Outcome.Data)
		testing.expect_value(t, reply, `{"data":{"continueSession":{"status":"found","accepted":true}}}`)
		testing.expect_value(t, writer.answer, answer)
		testing.expect_value(t, writer.op, runhost.Operation.Continue)
	}
}

@(test)
session_finished_heads_answer_without_a_write :: proc(t: ^testing.T) {
	Case :: struct {
		allow, document: string,
		question:        bool,
		outcome:         sm.Head_Outcome,
		want:            string,
		replies:         u8,
	}
	cases := []Case {
		{SESSION_CONTINUE_FIELD, EMPTY_DOC, false, .Succeeded, `{"data":{"continueSession":{"accepted":true,"status":"completed","diagnostics":[]}}}`, 1},
		{SESSION_CONTINUE_FIELD, EMPTY_DOC, false, .Cancelled, `{"data":{"continueSession":{"accepted":false,"status":"cancelled","diagnostics":["session 7 is cancelled and cannot be resumed; rerun from a step with noko workflow rerun"]}}}`, 0},
		{SESSION_CONTINUE_FIELD, ANSWER_DOC, true, .Succeeded, `{"data":{"continueSession":{"accepted":false,"status":"completed","diagnostics":["session is already completed; the continuation input was not delivered"]}}}`, 0},
		{SESSION_CONTINUE_FIELD, ANSWER_DOC, true, .Cancelled, `{"data":{"continueSession":{"accepted":false,"status":"cancelled","diagnostics":["session is already cancelled; the continuation input was not delivered"]}}}`, 0},
		{SESSION_RESUME_FIELD, RESUME_SESSION_DOC, false, .Succeeded, `{"data":{"resumeSession":{"result":{"accepted":true,"status":"completed","diagnostics":[]},"sessionId":"7","status":"completed","lineage":{"sessionId":"7","parentSessionId":null,"rootSessionId":"7","entryMode":"resume","sourceStepId":null}}}}`, 1},
		{SESSION_STOP_FIELD, STOP_DOC, false, .Cancelled, refusal(SESSION_STOP_FIELD, "SESSION_NOT_RUNNING"), 0},
		{SESSION_RESUME_FIELD, RESUME_SESSION_DOC, false, .Workflow_Failed, refusal(SESSION_RESUME_FIELD, "SESSION_CONTROL_UNAVAILABLE"), 0},
		{SESSION_RESUME_FIELD, RESUME_SESSION_DOC, false, .Unknown, refusal(SESSION_RESUME_FIELD, "SESSION_CONTROL_UNAVAILABLE"), 0},
	}
	for c in cases {
		read := Fake_Read{before = head(12, c.outcome)}
		owner := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
		host := session_host(t, c.allow, &read, &owner, c.question)
		text, _ := session_send(host, c.document)
		testing.expect_value(t, text, c.want)
		testing.expect_value(t, owner.calls, 0)
		testing.expect_value(t, host.serve.server.ctl.replies, c.replies)
		testing.expect(t, cs.cs_invariant(&host.serve.server.ctl))
	}
}

@(test)
session_invalid_requests_read_and_write_nothing :: proc(t: ^testing.T) {
	Case :: struct {
		allow, document, code: string,
		question:              bool,
	}
	cases := []Case {
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-2\", sessionId: \"7\"}) { status } }`, "SESSION_NOT_RUNNING", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"07\"}) { status } }`, "SESSION_NOT_RUNNING", false},
		{SESSION_RESUME_FIELD, `mutation { resumeSession(input: {workflowId: \"wf-1\", sessionId: \"8\"}) { status } }`, "SESSION_CONTROL_UNAVAILABLE", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\", reason: \"\"}) { status } }`, "UNSUPPORTED_OVERRIDE", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\", managerSessionId: \"m\"}) { status } }`, "UNSUPPORTED_OVERRIDE", false},
		{SESSION_RESUME_FIELD, `mutation { resumeSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}, options: {acknowledgeInterruptedExecutions: [\"x\"]}) { status } }`, "UNSUPPORTED_OVERRIDE", false},
		{SESSION_CONTINUE_FIELD, ANSWER_DOC, "CONTINUATION_UNSUPPORTED", false},
		{SESSION_CONTINUE_FIELD, EMPTY_DOC, "CONTINUATION_UNSUPPORTED", true},
		{SESSION_CONTINUE_FIELD, `mutation { continueSession(input: {workflowId: \"wf-1\", sessionId: \"7\", input: {answer: \"true\"}}) { status } }`, "CONTINUATION_UNSUPPORTED", true},
		{SESSION_CONTINUE_FIELD, `mutation { continueSession(input: {workflowId: \"wf-1\", sessionId: \"7\", input: {answer: true, more: 1}}) { status } }`, "CONTINUATION_UNSUPPORTED", true},
		{SESSION_CONTINUE_FIELD, `mutation { continueSession(input: {workflowId: \"wf-1\", sessionId: \"7\", input: {text: \"hello\"}}) { status } }`, "CONTINUATION_UNSUPPORTED", false},
		{SESSION_STOP_FIELD, `mutation { a: stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) { status } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) { s: status } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) { status } stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) { sessionId } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) @skip(if: true) { status } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { resumeSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) { status } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { workflowCancel(ifRevision: \"12\") }`, "errors", false},
		{SESSION_STOP_FIELD, `query { controlUnavailable }`, "errors", false},
		// Engine validation: types, unknown fields, arguments, nesting and hidden aliases.
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: 7}) { status } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\"}) { status } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\", more: 1}) { status } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation($i: StopSessionInput!) { stopSession(input: $i) { status } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) { status(x: 1) } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) { status { more } } }`, "errors", false},
		{SESSION_STOP_FIELD, `mutation { stopSession(input: {workflowId: \"wf-1\", sessionId: \"7\"}) { ...F } } fragment F on SessionMutationPayload { s: status }`, "errors", false},
		{SESSION_CONTINUE_FIELD, `mutation { continueSession(input: {workflowId: \"wf-1\", sessionId: \"7\", input: null}) { status } }`, "errors", false},
	}
	for c in cases {
		read := Fake_Read{before = head(12, .Pending)}
		owner := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
		host := session_host(t, c.allow, &read, &owner, c.question)
		text, outcome := session_send(host, c.document)
		testing.expectf(t, outcome != .Data && strings.contains(text, c.code), "%s: %s", c.document, text)
		testing.expectf(t, read.calls == 0 && owner.calls == 0, "%s: the store was reached", c.document)
		testing.expect_value(t, host.serve.server.ctl.dispatches, u8(0))
	}
}

@(test)
session_stale_and_failed_evidence_never_succeed :: proc(t: ^testing.T) {
	Case :: struct {
		before, after: sm.Observation,
		outcome:       runhost.Control_Outcome,
		revision:      u64,
		admit:         bool,
		code:          string,
		calls:         int,
	}
	pending := head(12, .Pending)
	cases := []Case {
		{head(13, .Pending), pending, .Confirmed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 0},
		{head(11, .Succeeded), pending, .Confirmed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 0},
		{{status = .Absent}, pending, .Confirmed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 0},
		{{status = .Failed}, pending, .Confirmed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 0},
		{pending, pending, .Refused, 12, false, "SESSION_CONTROL_UNAVAILABLE", 1},
		{pending, pending, .Unavailable, 12, false, "SESSION_CONTROL_UNAVAILABLE", 1},
		{pending, pending, .Failed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 1},
		{pending, pending, .Confirmed, 12, false, "SESSION_CONTROL_UNAVAILABLE", 1},
		{pending, head(13, .Pending), .Confirmed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 1},
		{pending, head(12, .Succeeded), .Confirmed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 1},
		{pending, head(12, .Pending, 4, 4), .Confirmed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 1},
		{pending, {status = .Failed}, .Confirmed, 12, true, "SESSION_CONTROL_UNAVAILABLE", 1},
	}
	for c, i in cases {
		read := Fake_Read{before = c.before, after = c.after}
		owner := Fake_Run{outcome = c.outcome, revision = c.revision, admit = c.admit}
		host := session_host(t, SESSION_RESUME_FIELD, &read, &owner)
		text, _ := session_send(host, RESUME_SESSION_DOC)
		testing.expectf(t, text == refusal(SESSION_RESUME_FIELD, c.code), "case %d: %s", i, text)
		testing.expectf(t, owner.calls == c.calls, "case %d: owner calls %d", i, owner.calls)
		testing.expect_value(t, host.serve.server.ctl.replies, u8(0))
		testing.expect(t, cs.cs_invariant(&host.serve.server.ctl))
	}
	// Stop keeps its own codes.
	stops := []struct{before: sm.Observation, code: string} {
		{{status = .Absent}, "SESSION_NOT_RUNNING"},
		{{status = .Failed}, "EXECUTION_READ_FAILED"},
		{pending, "EXECUTION_FAILED"},
	}
	for c in stops {
		read := Fake_Read{before = c.before, after = pending}
		owner := Fake_Run{outcome = .Unavailable, revision = 12}
		host := session_host(t, SESSION_STOP_FIELD, &read, &owner)
		text, _ := session_send(host, STOP_DOC)
		testing.expect_value(t, text, refusal(SESSION_STOP_FIELD, c.code))
	}
}

@(test)
session_retired_and_foreign_callers_reach_no_store :: proc(t: ^testing.T) {
	read := Fake_Read{before = head(12, .Succeeded)}
	owner := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
	host := session_host(t, SESSION_RESUME_FIELD, &read, &owner)
	other: u8
	response, err := session_mutation_execute_proc(rawptr(host), rawptr(&other), session_body(RESUME_SESSION_DOC), control_limits(), context.allocator)
	testing.expect(t, err == .None && response.outcome != .Data)
	gql.destroy_response(&response, context.allocator)
	testing.expect(t, cs.cs_retire(&host.serve.server.ctl))
	text, _ := session_send(host, RESUME_SESSION_DOC)
	testing.expect_value(t, text, refusal(SESSION_RESUME_FIELD, "SESSION_CONTROL_UNAVAILABLE"))
	testing.expect_value(t, read.calls, 0)
	testing.expect_value(t, owner.calls, 0)
}

// Every allocation of one request fails in turn. Allocations all precede the
// read, so a failed reservation reaches no store.
@(test)
session_reservation_failure_reaches_no_store :: proc(t: ^testing.T) {
	for fail_at in 0 ..< 4096 {
		read := Fake_Read{before = head(12, .Pending), after = head(12, .Pending)}
		owner := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
		host := session_host(t, SESSION_RESUME_FIELD, &read, &owner)
		fail := Typed_Fail{backing = context.allocator, fail_at = fail_at}
		allocator := mem.Allocator{procedure = typed_fail_proc, data = &fail}
		response, _ := session_mutation_execute_proc(rawptr(host), control_principal(&host.serve.server), session_body(RESUME_SESSION_DOC), control_limits(), allocator)
		if response.body != nil { gql.destroy_response(&response, allocator) }
		if fail.seen <= fail_at {
			testing.expect_value(t, owner.calls, 1)
			return
		}
		testing.expectf(t, read.calls == 0 && owner.calls == 0, "allocation %d reached the store", fail_at)
	}
	testing.expect(t, false, "the sweep did not reach a clean run")
}
