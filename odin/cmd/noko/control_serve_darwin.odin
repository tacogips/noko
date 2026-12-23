#+build darwin
package main

// Control mode of `noko workflow serve`:
//
//   noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R
//   noko workflow serve --control ID --store ROOT --once --allow resume --if-revision R [GRANT]
//   noko workflow serve --control ID --store ROOT --once --allow continue --if-revision R --question-id Q GRANT
//
// One authenticated loopback GraphQL mutation for one operator-selected saved
// run and one named operation. The mode is selected by a leading --control,
// after the --catalog and --runtime dispatch. Mixed modes, repeats, a missing
// --once or --allow, invalid operands and extra operands exit 2 before stdin is
// read or anything binds. The launch order, one-attempt lifetime and release
// order are those of the runtime host and live in oneshot_darwin.odin. The
// optional GRANT is the separate launch consent of the CLI and is never
// inferred from the bearer, the environment or the write scope.
//
// The public session mutations stopSession, resumeSession and continueSession
// use the same host with a workflow ID operand. Their GraphQL side is in
// session_mutations_darwin.odin.

import "core:mem"
import "core:time"
import cs "../../controlsession"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import sm "../../sessionmutations"
import tr "../../typedrun"
import "../../../vendor/odin-graphql/graphql/transport"

CONTROL_SERVE_USAGE :: "usage: noko workflow serve --control ID --store ROOT --once --allow cancel|resume|continue --if-revision R [--question-id Q] [GRANT]\n"
CONTROL_SERVE_HELP :: `usage: noko workflow serve --control ID --store ROOT --once --allow cancel --if-revision R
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

Control_Serve_Options :: struct {
	req:           runhost.Request,
	revision_text: string, // borrowed from argv
	question:      string, // borrowed from argv
	session:       bool, // a public session mutation
	verb:          sm.Verb,
	workflow_id:   string, // borrowed from argv
	session_text:  string, // borrowed from argv
}

@(private = "file")
control_serve_reserved :: proc(tok: string) -> bool {
	switch tok {
	case "--control", "--runtime", "--catalog", "--store", "--once", "--allow", "--if-revision", "--question-id", "--workflow-id", "--run-id", "--answer", "--help":
		return true
	}
	return false
}

// Match the borrowed tail literally. help is true only for `--control --help`.
control_serve_parse :: proc(tail: []string) -> (opts: Control_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--control" && tail[1] == "--help" { return {}, true, true }
	if len(tail) < 9 || tail[0] != "--control" || tail[2] != "--store" || tail[4] != "--once" || tail[5] != "--allow" || tail[7] != "--if-revision" {
		return {}, false, false
	}
	op: runhost.Operation
	verb: sm.Verb
	session := false
	switch tail[6] {
	case "cancel": op = .Cancel
	case "resume": op = .Resume
	case "continue": op = .Continue
	case SESSION_STOP_FIELD: op, verb, session = .Cancel, .Stop, true
	case SESSION_RESUME_FIELD: op, verb, session = .Resume, .Resume, true
	case SESSION_CONTINUE_FIELD: op, verb, session = .Resume, .Continue, true
	case: return {}, false, false
	}
	rest := 9
	question, workflow := "", ""
	if session {
		if len(tail) < 11 || tail[9] != "--workflow-id" || !tr.name_valid(tail[10]) { return {}, false, false }
		workflow = tail[10]
		rest = 11
		// A question turns an empty continuation into an answer.
		if verb == .Continue && len(tail) > rest && tail[rest] == "--question-id" {
			if len(tail) < rest + 2 || len(tail[rest + 1]) == 0 { return {}, false, false }
			op, question = .Continue, tail[rest + 1]
			rest += 2
		}
	} else if op == .Continue {
		if len(tail) < 12 || tail[9] != "--question-id" { return {}, false, false }
		question = tail[10]
		rest = 11
	}
	grant := tail[rest:]
	for tok in grant {
		if control_serve_reserved(tok) { return {}, false, false }
	}
	req, req_ok := runhost.control_request(op, tail[1], tail[3], tail[8], question, grant)
	if !req_ok { return {}, false, false }
	return Control_Serve_Options{req = req, revision_text = tail[8], question = question, session = session, verb = verb, workflow_id = workflow, session_text = tail[1]}, false, true
}

Control_Serve :: struct {
	server:      Control_Server,
	using shot:  Oneshot,
}

// Identify only a request carrying the launch bearer for this authority.
control_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Control_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = control_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

control_serve_close :: proc(serve: ^Control_Serve) {
	// Expiry, stop or release retires the write authority first.
	_ = cs.cs_retire(&serve.server.ctl)
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
control_mount_proc :: proc(ctx: rawptr) -> bool {
	return control_server_mount_ok(cast(^Control_Server)ctx)
}

// Entry for argv after `workflow serve` when it begins with --control.
control_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := control_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, CONTROL_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, CONTROL_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := control_serve_run(opts, start)
	// Every resource is released by now. Restore the signals and report the stop.
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
control_serve_run :: proc(opts: Control_Serve_Options, start: time.Tick) -> int {
	if opts.session { return session_mutation_serve_run(opts, start) }
	serve: Control_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !control_server_init(&serve.server, opts.req, opts.revision_text, opts.question, control_run_native, nil) {
		return catalog_serve_fail("operands", 1)
	}
	serve.server.run_ctx = rawptr(&serve.server)
	serve.server.start = start
	defer control_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = control_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, control_mount_proc, rawptr(&serve.server),
		control_server_execute_proc, rawptr(&serve.server), control_serve_identify, rawptr(&serve),
		control_limits(), start,
	)
}
