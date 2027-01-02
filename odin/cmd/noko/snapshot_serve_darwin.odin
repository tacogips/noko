#+build darwin
package main

// Snapshot mode of `noko workflow serve`:
//
//   noko workflow serve --session-snapshot N --store ROOT --once --allow snapshot
//
// One authenticated loopback workflowSession query for one saved run. Invalid
// forms exit 2 before stdin, any store or a bind. The listener, deadline, token
// and release loop are shared with the other hosts in oneshot_darwin.odin.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import ss "../../sessionsnapshot"

SNAPSHOT_SERVE_USAGE :: "usage: noko workflow serve --session-snapshot N --store ROOT --once --allow snapshot\n"
SNAPSHOT_SERVE_HELP :: `usage: noko workflow serve --session-snapshot N --store ROOT --once --allow snapshot
Serve the workflowSession query of one saved run on 127.0.0.1 over GraphQL.
N is the run id (a canonical positive decimal) and ROOT an absolute private
store. Both are fixed at launch and no request can name another run. Nothing
launches, resumes, repairs or writes a run. stdin carries exactly 64 lowercase
hex characters and one LF, then EOF. The request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served and the server
stops after 60 seconds (hard alarm at 61).
Query: query($id: String!) { workflowSession(sessionId: $id) }
`

Snapshot_Serve_Options :: struct {
	id_text: string, // borrowed from argv
	root:    string, // borrowed from argv
}

snapshot_serve_parse :: proc(tail: []string) -> (opts: Snapshot_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--session-snapshot" && (tail[1] == "--help" || tail[1] == "-h") { return {}, true, true }
	if len(tail) != 7 || tail[0] != "--session-snapshot" || tail[2] != "--store" || tail[4] != "--once" || tail[5] != "--allow" || tail[6] != ss.GRANT { return }
	id, id_ok := runhost.canonical_run_id(tail[1])
	if !id_ok || id == 0 || !runhost.root_spelling_ok(tail[3]) { return }
	return {id_text = tail[1], root = tail[3]}, false, true
}

Snapshot_Serve :: struct {
	server:     Snapshot_Server,
	using shot: Oneshot,
}

@(private = "file")
snapshot_mount_proc :: proc(ctx: rawptr) -> bool {
	return snapshot_server_mount_ok(cast(^Snapshot_Server)ctx)
}

// Entry for argv after `workflow serve` when it begins with --session-snapshot.
snapshot_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := snapshot_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, SNAPSHOT_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, SNAPSHOT_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	serve: Snapshot_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !snapshot_server_init(&serve.server, opts.root, opts.id_text, snapshot_read_confirmed, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer oneshot_close(&serve.shot, &serve.server.session)
	serve.session = &serve.server.session
	serve.principal = snapshot_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, snapshot_mount_proc, rawptr(&serve.server),
		snapshot_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		runtime_limits(), start,
	)
}
