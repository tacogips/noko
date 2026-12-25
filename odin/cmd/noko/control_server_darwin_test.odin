#+test
#+build darwin
package main

import "core:strings"
import "core:testing"
import cs "../../controlsession"
import runhost "../../runhost"
import rs "../../runtimesession"
import gql "../../../vendor/odin-graphql/graphql"

// Synthetic owner: counts entries at the typed boundary and records the operands
// the host passed, which come from launch arguments and typed variables only.
Fake_Run :: struct {
	calls:    int,
	outcome:  runhost.Control_Outcome,
	revision: u64,
	admit:    bool, // call the admission callback like the real owner does
	answer:   bool,
	run_id:   u64,
	root:     string,
	op:       runhost.Operation,
}

fake_run :: proc(ctx: rawptr, req: runhost.Request, guard: ^runhost.Control_Guard) -> runhost.Control_Result {
	f := cast(^Fake_Run)ctx
	f.calls += 1
	f.answer, f.run_id, f.root, f.op = req.answer, req.run_id, req.root, req.op
	if f.admit && !guard.admit(guard.admit_ctx) { return {outcome = .Refused} }
	return {outcome = f.outcome, revision = f.revision}
}

CONTROL_ROOT :: "/CANARY-ROOT-SENTINEL/store"
CONTROL_Q_UNIT :: "0123456789abcdef"
CONTROL_Q :: CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT +
	CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT + CONTROL_Q_UNIT
CONTROL_GRANT :: [?]string{"--authorize-launch", "--claude", "/opt/claude", "--workdir", "/tmp/work", "--home", "/tmp/home"}

// A server driven to the point where the transport authenticated one request.
@(private = "file")
control_request_server :: proc(t: ^testing.T, server: ^Control_Server, fake: ^Fake_Run, op: runhost.Operation, identified := true) {
	grant := CONTROL_GRANT
	tokens: []string
	if op == .Continue { tokens = grant[:] }
	question := CONTROL_Q if op == .Continue else ""
	req, ok := runhost.control_request(op, "7", CONTROL_ROOT, "12", question, tokens)
	testing.expect(t, ok)
	testing.expect(t, control_server_init(server, req, "12", question, fake_run, fake))
	testing.expect(t, control_server_mount_ok(server))
	testing.expect(t, rs.rs_prepare(&server.session, true) && rs.rs_bind(&server.session, true))
	testing.expect(t, rs.rs_begin(&server.session))
	if identified { testing.expect(t, rs.rs_identify(&server.session, true)) }
}

@(private = "file")
control_body :: proc(document: string, variables := "") -> []byte {
	text := strings.concatenate({`{"query":"`, document, `"`, `,"variables":` if len(variables) > 0 else "", variables, `}`}, context.temp_allocator)
	return transmute([]byte)text
}

@(private = "file")
control_run :: proc(server: ^Control_Server, body: []byte, override: Maybe(gql.Limits) = nil) -> (text: string, outcome: gql.Outcome) {
	limits := override.? or_else control_limits()
	response, err := control_server_execute_proc(rawptr(server), control_principal(server), body, limits, context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	if err != .None { return "", .Rejected }
	return strings.clone(string(response.body), context.temp_allocator), response.outcome
}

// The success envelope of the design: the quoted digits, then JSON whitespace.
@(private = "file")
control_expected :: proc(field: string, revision: u64) -> string {
	text, _ := runtime_decimal(revision, context.temp_allocator)
	pad := strings.repeat(" ", cs.MAX_REVISION_DIGITS - len(text), context.temp_allocator)
	return strings.concatenate({`{"data":{"`, field, `":"`, text, `"`, pad, `}}`}, context.temp_allocator)
}

RESUME_DOC ::`mutation { workflowResume(ifRevision: \"12\") }`

@(test)
control_parse_accepts_only_the_exact_forms :: proc(t: ^testing.T) {
	cancel := []string{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "cancel", "--if-revision", "12"}
	opts, help, ok := control_serve_parse(cancel)
	testing.expect(t, ok && !help)
	testing.expect_value(t, opts.req.op, runhost.Operation.Cancel)
	testing.expect_value(t, opts.req.run_id, u64(7))
	_, help2, ok2 := control_serve_parse({"--control", "--help"})
	testing.expect(t, ok2 && help2)
	resume := []string{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "resume", "--if-revision", "12"}
	_, _, ok = control_serve_parse(resume)
	testing.expect(t, ok, "resume without a grant parses")
	bad := [][]string {
		{"--control", "7", "--store", CONTROL_ROOT, "--allow", "cancel", "--if-revision", "12"},
		{"--control", "07", "--store", CONTROL_ROOT, "--once", "--allow", "cancel", "--if-revision", "12"},
		{"--control", "0", "--store", CONTROL_ROOT, "--once", "--allow", "cancel", "--if-revision", "12"},
		{"--control", "7", "--store", "relative", "--once", "--allow", "cancel", "--if-revision", "12"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "status", "--if-revision", "12"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "cancel", "--if-revision", "0"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "cancel", "--if-revision", "4097"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "cancel", "--if-revision", "12", "--authorize-launch"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "resume", "--if-revision", "12", "--once"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "resume", "--if-revision", "12", "--runtime", "7"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "continue", "--if-revision", "12"},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "continue", "--if-revision", "12", "--question-id", CONTROL_Q},
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "continue", "--if-revision", "12", "--question-id", "abc", "--authorize-launch"},
	}
	for tail in bad {
		_, _, accepted := control_serve_parse(tail)
		testing.expect(t, !accepted, strings.join(tail, " ", context.temp_allocator))
	}
}

// Authored apart from the production constants so a changed line is detected.
CONTROL_EXPECTED_USAGE :: "usage: noko workflow serve --control ID --store ROOT --once --allow cancel|resume|continue --if-revision R [--question-id Q] [GRANT]\n"
CONTROL_EXPECTED_HELP :: `usage: noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R
       noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]
       noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT
Serve exactly one confirmed workflow mutation on 127.0.0.1 over GraphQL. ID is
the run id (a positive decimal), ROOT an absolute private store, R the checked
revision and Q the 224 hex character question id of a parked run. GRANT is the
complete launch grant of "noko workflow resume" and is separate consent. stdin
carries exactly 64 lowercase hex characters and one LF, then EOF; the request
sends it as "Authorization: Bearer <secret>". On success stdout receives one
line, http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Mutation: workflowCancel(ifRevision: "R")
          workflowResume(ifRevision: "R")
          workflowContinue(ifRevision: "R", questionId: "Q", answer: true)
Only the named mutation is mounted. The answer is true or false and both
continue. The result is one String, the confirmed revision in decimal. A
refused, stale, busy, unconfirmed or expired operation answers with a fixed
error and no data. After a lost reply, inspect with "noko session status".

Session mutations on a run bound to the workflow ID W:
  --allow stopSession --if-revision R --workflow-id W
  --allow resumeSession --if-revision R --workflow-id W [GRANT]
  --allow continueSession --if-revision R --workflow-id W [GRANT]
  --allow continueSession --if-revision R --workflow-id W --question-id Q GRANT
Mutation: stopSession(input: {workflowId: "W", sessionId: "ID"})
          resumeSession(input: {workflowId: "W", sessionId: "ID"})
            { result { accepted status diagnostics } sessionId status
              lineage { sessionId parentSessionId rootSessionId entryMode sourceStepId } }
          continueSession(input: {workflowId: "W", sessionId: "ID", input: {}})
            { accepted status diagnostics }
With Q the input is {answer: true} or {answer: false}. Reasons, manager
sessions, acknowledgements and other input are refused before any read.
`

@(test)
control_help_and_usage_are_pinned :: proc(t: ^testing.T) {
	testing.expect_value(t, CONTROL_SERVE_HELP, CONTROL_EXPECTED_HELP)
	testing.expect_value(t, CONTROL_SERVE_USAGE, CONTROL_EXPECTED_USAGE)
}

@(private = "file")
control_session_tail :: proc(verb: string, extra: []string, revision := "12", workflow := "demo") -> []string {
	head := []string{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", verb, "--if-revision", revision, "--workflow-id", workflow}
	tail := make([dynamic]string, context.temp_allocator)
	append(&tail, ..head)
	append(&tail, ..extra)
	return tail[:]
}

@(test)
control_parse_covers_session_mutation_tails :: proc(t: ^testing.T) {
	grant_array := CONTROL_GRANT
	grant := grant_array[:]
	answer := make([dynamic]string, context.temp_allocator)
	append(&answer, "--question-id", CONTROL_Q)
	append(&answer, ..grant)
	good := [][]string {
		control_session_tail("stopSession", nil),
		control_session_tail("resumeSession", nil),
		control_session_tail("resumeSession", grant),
		control_session_tail("continueSession", nil),
		control_session_tail("continueSession", grant),
		control_session_tail("continueSession", answer[:]),
	}
	for tail in good {
		opts, help, ok := control_serve_parse(tail)
		testing.expect(t, ok && !help && opts.session, strings.join(tail, " ", context.temp_allocator))
		testing.expect_value(t, opts.workflow_id, "demo")
	}
	bad := [][]string {
		// grants
		control_session_tail("stopSession", grant),
		control_session_tail("continueSession", {"--question-id", CONTROL_Q}),
		control_session_tail("resumeSession", {"--once"}),
		control_session_tail("resumeSession", {"--runtime"}),
		control_session_tail("resumeSession", {"--answer"}),
		control_session_tail("resumeSession", {"--workflow-id"}),
		// question
		control_session_tail("stopSession", answer[:]),
		control_session_tail("resumeSession", answer[:]),
		control_session_tail("continueSession", {"--question-id", "", "--authorize-launch"}),
		control_session_tail("continueSession", {"--question-id", "abc", "--authorize-launch"}),
		control_session_tail("continueSession", {"--question-id"}),
		// revision
		control_session_tail("stopSession", nil, "0"),
		control_session_tail("resumeSession", nil, "4097"),
		control_session_tail("continueSession", nil, "03"),
		// workflow
		control_session_tail("stopSession", nil, "12", "bad name"),
		control_session_tail("resumeSession", {"--workflow-id", "demo"}),
		control_session_tail("cancel", nil),
		control_session_tail("resume", nil),
		control_session_tail("continue", nil),
		{"--control", "7", "--store", CONTROL_ROOT, "--once", "--allow", "stopSession", "--if-revision", "12"},
	}
	for tail in bad {
		_, _, accepted := control_serve_parse(tail)
		testing.expect(t, !accepted, strings.join(tail, " ", context.temp_allocator))
	}
}

@(test)
control_resume_success_fills_the_reserved_slot :: proc(t: ^testing.T) {
	fake := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
	server: Control_Server
	control_request_server(t, &server, &fake, .Resume)
	text, outcome := control_run(&server, control_body(RESUME_DOC))
	testing.expect_value(t, outcome, gql.Outcome.Data)
	testing.expect_value(t, text, control_expected("workflowResume", 12))
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, fake.run_id, u64(7))
	testing.expect_value(t, fake.root, CONTROL_ROOT)
	testing.expect_value(t, server.dispatches, 1)
	testing.expect_value(t, server.admissions, 1)
	testing.expect(t, cs.cs_invariant(&server.ctl))
	testing.expect_value(t, server.ctl.replies, u8(1))
	testing.expect_value(t, server.session.read, rs.Read_State.Succeeded)
}

@(test)
control_continue_carries_both_answers_through_variables_and_fragments :: proc(t: ^testing.T) {
	for answer in ([?]bool{true, false}) {
		fake := Fake_Run{outcome = .Confirmed, revision = 4096, admit = true}
		server: Control_Server
		control_request_server(t, &server, &fake, .Continue)
		document := `mutation($r: String!, $q: String!, $a: Boolean!) { ...F } fragment F on Mutation { workflowContinue(ifRevision: $r, questionId: $q, answer: $a) }`
		raw := strings.concatenate({`{"query":"`, document, `","variables":{"r":"12","q":"`, CONTROL_Q, `","a":`, "true" if answer else "false", `}}`}, context.temp_allocator)
		text, outcome := control_run(&server, transmute([]byte)raw)
		testing.expect_value(t, outcome, gql.Outcome.Data)
		testing.expect_value(t, text, control_expected("workflowContinue", 4096))
		testing.expect_value(t, fake.calls, 1)
		testing.expect_value(t, fake.answer, answer)
		testing.expect_value(t, fake.op, runhost.Operation.Continue)
	}
}

// Every refused document reaches no owner and no dispatch.
@(test)
control_refused_documents_perform_no_dispatch :: proc(t: ^testing.T) {
	documents := [?]string {
		`mutation { workflowResume(ifRevision: \"11\") }`,
		`mutation { workflowResume(ifRevision: \"012\") }`,
		`mutation { workflowResume }`,
		`mutation { workflowResume(ifRevision: 12) }`,
		`mutation { workflowResume(ifRevision: null) }`,
		`mutation { workflowResume(ifRevision: \"12\", runId: \"9\") }`,
		`mutation { workflowResume(ifRevision: \"12\", path: \"/x\") }`,
		`mutation { workflowCancel(ifRevision: \"12\") }`,
		`mutation { workflowContinue(ifRevision: \"12\", questionId: \"q\", answer: true) }`,
		`mutation { a: workflowResume(ifRevision: \"12\") }`,
		`mutation { workflowResume(ifRevision: \"12\") workflowResume(ifRevision: \"12\") }`,
		`mutation { a: workflowResume(ifRevision: \"12\") b: workflowResume(ifRevision: \"12\") }`,
		`mutation { ...F } fragment F on Mutation { ...F }`,
		`mutation { ...F ...F } fragment F on Mutation { workflowResume(ifRevision: \"12\") }`,
		`mutation { workflowResume(ifRevision: \"12\") @skip(if: true) }`,
		`mutation { workflowResume(ifRevision: \"12\") @include(if: null) }`,
		`mutation($r: Int!) { workflowResume(ifRevision: $r) }`,
		`mutation { workflowResume(ifRevision: \"12\") { x } }`,
		`query { controlUnavailable }`,
		`{ controlUnavailable }`,
		`{ sessionStatus { sessionId } }`,
		`subscription { workflowResume(ifRevision: \"12\") }`,
		`query { workflowResume(ifRevision: \"12\") }`,
		`mutation { workflowResume(ifRevision: \"12\") } query { controlUnavailable }`,
	}
	for document in documents {
		fake := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
		server: Control_Server
		control_request_server(t, &server, &fake, .Resume)
		text, outcome := control_run(&server, control_body(document))
		testing.expect(t, outcome != .Data, document)
		testing.expect_value(t, fake.calls, 0)
		testing.expect_value(t, server.dispatches, 0)
		testing.expect_value(t, server.admissions, 0)
		testing.expect_value(t, server.ctl.dispatches, u8(0))
		testing.expect(t, !strings.contains(text, "CANARY") && !strings.contains(text, "workflowResume\":\""), text)
	}
}

@(test)
control_continue_rejects_wrong_question_and_extra_scope :: proc(t: ^testing.T) {
	documents := [?]string {
		`mutation { workflowContinue(ifRevision: \"12\", questionId: \"ab\", answer: true) }`,
		`mutation { workflowContinue(ifRevision: \"12\", answer: true) }`,
		`mutation { workflowContinue(ifRevision: \"12\", questionId: \"0123\", answer: \"true\") }`,
		`mutation { workflowContinue(ifRevision: \"12\", questionId: null, answer: true) }`,
	}
	for document in documents {
		fake := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
		server: Control_Server
		control_request_server(t, &server, &fake, .Continue)
		_, outcome := control_run(&server, control_body(document))
		testing.expect(t, outcome != .Data, document)
		testing.expect_value(t, fake.calls, 0)
	}
}

@(test)
control_owner_refusals_are_fixed_errors_with_no_success :: proc(t: ^testing.T) {
	outcomes := [?]runhost.Control_Outcome{.Refused, .Unavailable, .Failed}
	for result in outcomes {
		fake := Fake_Run{outcome = result, revision = 12, admit = false}
		server: Control_Server
		control_request_server(t, &server, &fake, .Resume)
		text, outcome := control_run(&server, control_body(RESUME_DOC))
		testing.expect(t, outcome != .Data, text)
		testing.expect(t, strings.contains(text, "RESOLVER"), text)
		testing.expect(t, !strings.contains(text, "CANARY"), text)
		testing.expect_value(t, fake.calls, 1)
		testing.expect_value(t, server.ctl.settlements, u8(0))
		testing.expect_value(t, server.ctl.replies, u8(0))
		testing.expect(t, cs.cs_invariant(&server.ctl))
	}
}

@(test)
control_confirmed_without_admission_is_never_success :: proc(t: ^testing.T) {
	fake := Fake_Run{outcome = .Confirmed, revision = 12, admit = false}
	server: Control_Server
	control_request_server(t, &server, &fake, .Resume)
	text, outcome := control_run(&server, control_body(RESUME_DOC))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, server.ctl.replies, u8(0))
}

@(test)
control_retired_generation_refuses_at_the_owner_admission :: proc(t: ^testing.T) {
	fake := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
	server: Control_Server
	control_request_server(t, &server, &fake, .Resume)
	testing.expect(t, cs.cs_retire(&server.ctl))
	text, outcome := control_run(&server, control_body(RESUME_DOC))
	testing.expect(t, outcome != .Data, text)
	testing.expect_value(t, server.admissions, 0)
}

@(test)
control_serves_at_most_one_dispatch :: proc(t: ^testing.T) {
	fake := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
	server: Control_Server
	control_request_server(t, &server, &fake, .Resume)
	_, first := control_run(&server, control_body(RESUME_DOC))
	testing.expect_value(t, first, gql.Outcome.Data)
	_, second := control_run(&server, control_body(RESUME_DOC))
	testing.expect(t, second != .Data)
	testing.expect_value(t, fake.calls, 1)
	testing.expect_value(t, server.dispatches, 1)
}

@(test)
control_foreign_principal_and_unidentified_requests_dispatch_nothing :: proc(t: ^testing.T) {
	fake := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
	server: Control_Server
	control_request_server(t, &server, &fake, .Resume, identified = false)
	_, outcome := control_run(&server, control_body(RESUME_DOC))
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, fake.calls, 0)
	other: u8
	response, err := control_server_execute_proc(rawptr(&server), rawptr(&other), control_body(RESUME_DOC), control_limits(), context.allocator)
	defer gql.destroy_response(&response, context.allocator)
	testing.expect(t, err == .None && response.outcome != .Data)
	testing.expect_value(t, fake.calls, 0)
}

@(test)
control_response_budget_is_checked_before_dispatch :: proc(t: ^testing.T) {
	// The fixed error is at least MIN_RESPONSE_BYTES, so a smaller budget is not
	// mountable and must refuse before any owner entry.
	fake := Fake_Run{outcome = .Confirmed, revision = 12, admit = true}
	server: Control_Server
	control_request_server(t, &server, &fake, .Resume)
	small := control_limits()
	small.response_bytes = gql.MIN_RESPONSE_BYTES - 1
	_, outcome := control_run(&server, control_body(RESUME_DOC), small)
	testing.expect(t, outcome != .Data)
	testing.expect_value(t, fake.calls, 0)
	// The smallest mountable budget still fits the envelope and succeeds.
	fit := control_limits()
	fit.response_bytes = gql.MIN_RESPONSE_BYTES
	fake2 := Fake_Run{outcome = .Confirmed, revision = 1, admit = true}
	server2: Control_Server
	control_request_server(t, &server2, &fake2, .Resume)
	text, outcome2 := control_run(&server2, control_body(RESUME_DOC), fit)
	testing.expect_value(t, outcome2, gql.Outcome.Data)
	testing.expect_value(t, text, control_expected("workflowResume", 1))
}
