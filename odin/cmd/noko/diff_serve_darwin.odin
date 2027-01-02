#+build darwin
package main

// Session comparison mode of `noko workflow serve`:
//
//   noko workflow serve --session-diff LEFT RIGHT --store ROOT --once
//
// One authenticated loopback GraphQL read of one confirmed comparison of two
// operator-named saved runs in one store. The mode is selected by a leading
// --session-diff, after the any-position --catalog dispatch. Mixed modes, extra
// grants, duplicate flags, a missing --once and invalid operands exit 2 before
// stdin is read, the store is touched or anything binds. The listener, deadline,
// token and release loop are shared with the other hosts in oneshot_darwin.odin.
// The run never creates, repairs, resumes, launches or writes anything. The only
// store access is the one read the session wrapper grants.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import runhost "../../runhost"

DIFF_SERVE_USAGE :: "usage: noko workflow serve --session-diff LEFT RIGHT --store ROOT --once\n"
DIFF_SERVE_HELP :: `usage: noko workflow serve --session-diff LEFT RIGHT --store ROOT --once
Serve one confirmed comparison of two saved runs on 127.0.0.1 over GraphQL.
LEFT and RIGHT are run ids (positive decimals, equal ids compare a run with
itself) and ROOT an absolute private store. The ordered pair and the store are
fixed at launch and no request can name another. Nothing launches, resumes,
repairs or writes a run. stdin carries exactly 64 lowercase hex characters
and one LF, then EOF. The request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 512 KiB.
Query: { sessionDiff {
  left { sessionId revision terminal rows }
  right { sessionId revision terminal rows }
  compatible equal definitionChanged policyChanged terminalChanged
  added removed changed unchanged
  entries { kind step wave item occurrence left right leftFailure rightFailure
            leftAttempt rightAttempt leftIssuances rightIssuances resultChanged } } }
One root field without arguments, no aliases, and a document of at most 8 KiB.
Any valid subset of the fields may be selected. The answer equals the diff of
noko session diff LEFT RIGHT --store ROOT --output json for the same confirmed
heads. Ids, revisions and attempts are decimal strings. The four counts are
null when the definitions are incompatible. A busy, missing, torn, stale or
mismatched run answers with the RESOLVER error and null data, with no read
detail.
`

Diff_Serve_Options :: struct {
	left:  u64,
	right: u64,
	root:  string, // borrowed from argv
}

// Match the borrowed tail literally: `--session-diff LEFT RIGHT --store ROOT
// --once`, or `--session-diff --help`. Anything else is invalid.
diff_serve_parse :: proc(tail: []string) -> (opts: Diff_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--session-diff" && tail[1] == "--help" { return {}, true, true }
	if len(tail) != 6 || tail[0] != "--session-diff" || tail[3] != "--store" || tail[5] != "--once" { return {}, false, false }
	left, left_ok := runhost.canonical_run_id(tail[1])
	right, right_ok := runhost.canonical_run_id(tail[2])
	if !left_ok || !right_ok || !runhost.root_spelling_ok(tail[4]) { return {}, false, false }
	return Diff_Serve_Options{left = left, right = right, root = tail[4]}, false, true
}

Diff_Serve :: struct {
	server:     Diff_Server,
	using shot: Oneshot,
}

@(private = "file")
diff_serve_close :: proc(serve: ^Diff_Serve) {
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
diff_mount_proc :: proc(ctx: rawptr) -> bool {
	return diff_server_mount_ok(cast(^Diff_Server)ctx)
}

// Entry for argv after `workflow serve` when it begins with --session-diff.
diff_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := diff_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, DIFF_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, DIFF_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return diff_serve_run(opts, start)
}

@(private = "file")
diff_serve_run :: proc(opts: Diff_Serve_Options, start: time.Tick) -> int {
	serve: Diff_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !diff_server_init(&serve.server, opts.root, opts.left, opts.right, diff_read_confirmed, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer diff_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = diff_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, diff_mount_proc, rawptr(&serve.server),
		diff_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		diff_limits(), start,
	)
}
