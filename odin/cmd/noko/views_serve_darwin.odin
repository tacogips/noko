#+build darwin
package main

// Session views mode of `noko workflow serve`:
//
//   noko workflow serve --session-views N --store ROOT --once --allow GRANT
//
// One authenticated loopback GraphQL read of one operator-granted safe view of
// one saved run: family, result or progress. The mode is selected by a leading
// --session-views, after the any-position --catalog dispatch. Mixed modes,
// extra grants, duplicate flags, a missing --once or --allow and invalid
// operands exit 2 before stdin is read, the store is touched or anything binds.
// The listener, deadline, token and release loop are shared with the other
// hosts in oneshot_darwin.odin. The run never creates, repairs, resumes,
// launches or writes anything. The only store access is the one read the
// session wrapper grants.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import sv "../../sessionview"

VIEWS_SERVE_USAGE :: "usage: noko workflow serve --session-views N --store ROOT --once --allow family|result|progress\n"
VIEWS_SERVE_HELP :: `usage: noko workflow serve --session-views N --store ROOT --once --allow family|result|progress
Serve one read-only safe view of one saved run on 127.0.0.1 over GraphQL.
N is the run id (a positive decimal) and ROOT an absolute private store. The
run, the store and the one granted view are fixed at launch and no request can
name another. Nothing launches, resumes, repairs or writes a run. stdin carries
exactly 64 lowercase hex characters and one LF, then EOF. The request sends it
as "Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Query by grant, each with the same envelope { code view { ... } }:
  family   { sessionFamily { code view { sessionId revision terminal link
             child { ordinal attempt phase terminal } } } }
  result   { sessionResult { code view { sessionId revision terminal status } } }
  progress { sessionProgress { code view { sessionId revision terminal
             engine { engineRevision attempts receipts allowanceUsed allowanceLeft } } } }
One root field without arguments and a document of at most 8 KiB. Integers are
decimal strings. terminal is the CLI cause or null. code is OK with a view, or
one of MISSING, CORRUPT, MIXED, STALE, UNMONITORED, POLICY, UNSUPPORTED, LIMIT
and IO with a null view. Result reports receipt status only and promises no
result blob or export. No prompt, path, digest or payload is ever returned. An
admission, allocation or settlement failure answers with a GraphQL error and
null data, with no read detail.
`

Views_Serve_Options :: struct {
	run_id: u64,
	root:   string, // borrowed from argv
	grant:  sv.Grant,
}

// Match the borrowed tail literally: `--session-views N --store ROOT --once
// --allow GRANT`, or `--session-views --help`. Anything else is invalid.
views_serve_parse :: proc(tail: []string) -> (opts: Views_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--session-views" && tail[1] == "--help" { return {}, true, true }
	if len(tail) != 7 || tail[0] != "--session-views" || tail[2] != "--store" || tail[4] != "--once" || tail[5] != "--allow" { return {}, false, false }
	id, id_ok := runhost.canonical_run_id(tail[1])
	grant := sv.grant_of(tail[6])
	if !id_ok || !runhost.root_spelling_ok(tail[3]) || grant == .None { return {}, false, false }
	return Views_Serve_Options{run_id = id, root = tail[3], grant = grant}, false, true
}

Views_Serve :: struct {
	server:     Views_Server,
	using shot: Oneshot,
}

@(private = "file")
views_serve_close :: proc(serve: ^Views_Serve) {
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
views_mount_proc :: proc(ctx: rawptr) -> bool {
	return views_server_mount_ok(cast(^Views_Server)ctx)
}

// Entry for argv after `workflow serve` when it begins with --session-views.
views_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := views_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, VIEWS_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, VIEWS_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return views_serve_run(opts, start)
}

@(private = "file")
views_serve_run :: proc(opts: Views_Serve_Options, start: time.Tick) -> int {
	serve: Views_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !views_server_init(&serve.server, opts.root, opts.run_id, opts.grant, views_read_confirmed, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer views_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = views_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, views_mount_proc, rawptr(&serve.server),
		views_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		runtime_limits(), start,
	)
}
