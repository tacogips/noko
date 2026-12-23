#+build darwin
package main

// Loop view mode of `noko workflow serve`:
//
//   noko workflow serve --loop-views DEFINITION ID@REV [ID@REV ...] --store ROOT --once
//
// One authenticated loopback GraphQL request over up to eight granted review
// runs. Invalid operands exit 2 before stdin, any store or a bind. The token,
// listener, deadline and release loop are those of oneshot_darwin.odin.

import "core:mem"
import "core:time"
import flowapi "../../flowapi"
import lv "../../loopviews"
import pdfcli "../../pdfcli"
import runhost "../../runhost"

LOOP_SERVE_USAGE :: "usage: noko workflow serve --loop-views DEFINITION ID@REV [ID@REV ...] --store ROOT --once\n"
LOOP_SERVE_HELP :: `usage: noko workflow serve --loop-views DEFINITION ID@REV [ID@REV ...] --store ROOT --once
Serve one read of saved review runs on 127.0.0.1 over GraphQL. DEFINITION is the
64 lowercase hex source digest, each ID@REV one of 1 to 8 distinct run ids with
its confirmed revision (1 to 4096) and ROOT an absolute private store. Nothing
launches, resumes, repairs or writes a run. stdin carries exactly 64 lowercase
hex characters and one LF, then EOF. The request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Query roots:
  loopEvidence(sessionId: String!) {
    sessionId revision workflow status
    steps { stepId executionId status } gates { decision stepId executionId } }
  loopSessions(workflow: String, status: String, gateDecision: String, limit: Int)
    { sessionId revision workflow status gates { decision stepId executionId } }
  loopWorkflowStats(workflow: String, status: String, gateDecision: String, limit: Int)
    { sessions gates }
  loopEvidenceDiff(sessionId: String!, baselineSessionId: String!) { path before after }
Lists are ordered by run id and hold 1 to 50 sessions. A run that is busy,
missing, damaged, stale or mismatched answers with the RESOLVER error and null
data, with no read detail.
`

Loop_Serve_Options :: struct {
	definition: string, // borrowed from argv
	root:       string, // borrowed from argv
	ids:        [lv.MAX_RUNS]u64,
	revisions:  [lv.MAX_RUNS]u64,
	n:          int,
}

// Match the borrowed tail literally, or `--loop-views --help`.
loop_serve_parse :: proc(tail: []string) -> (opts: Loop_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--loop-views" && tail[1] == "--help" { return {}, true, true }
	n := len(tail) - 5
	if n < 1 || n > lv.MAX_RUNS || tail[0] != "--loop-views" || tail[len(tail) - 3] != "--store" ||
	   tail[len(tail) - 1] != "--once" { return {}, false, false }
	_, digest_ok := loop_parse_definition(tail[1])
	root := tail[len(tail) - 2]
	if !digest_ok || !runhost.root_spelling_ok(root) { return {}, false, false }
	result := Loop_Serve_Options{definition = tail[1], root = root, n = n}
	for operand, i in tail[2 : 2 + n] {
		at := -1
		for k in 0 ..< len(operand) {
			if operand[k] == '@' {
				at = k
				break
			}
		}
		if at < 0 { return {}, false, false }
		id, id_ok := runhost.canonical_run_id(operand[:at])
		revision, rev_ok := runhost.canonical_run_id(operand[at + 1:])
		if !id_ok || !rev_ok || revision > 4096 { return {}, false, false }
		for prior in 0 ..< i {
			if result.ids[prior] == id { return {}, false, false }
		}
		result.ids[i], result.revisions[i] = id, revision
	}
	return result, false, true
}

Loop_Serve :: struct {
	server:     Loop_Server,
	using shot: Oneshot,
}

@(private = "file")
loop_mount_proc :: proc(ctx: rawptr) -> bool {
	return loop_server_mount_ok(cast(^Loop_Server)ctx)
}

// Entry for argv after `workflow serve` when it begins with --loop-views.
loop_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := loop_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, LOOP_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, LOOP_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return loop_serve_run(opts, start)
}

@(private = "file")
loop_serve_run :: proc(options: Loop_Serve_Options, start: time.Tick) -> int {
	opts := options
	serve: Loop_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !loop_server_init(&serve.server, opts.root, opts.definition, opts.ids[:opts.n], opts.revisions[:opts.n],
		loop_store_source(), context.allocator) {
		return catalog_serve_fail("operands", 1)
	}
	defer {
		oneshot_close(&serve.shot, &serve.server.session)
		serve.server.schema = {}
	}
	serve.session = &serve.server.session
	serve.principal = loop_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, loop_mount_proc, rawptr(&serve.server),
		loop_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		flowapi.service_limits(), start,
	)
}
