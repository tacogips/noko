#+build darwin
package main

// Work mode of `noko work`:
//
//   noko work serve --store ROOT --topic TOPIC --once
//
// One authenticated loopback GraphQL read of the committed task list of one
// explicitly named topic. The mode is selected by a leading `serve` after
// `work`. Missing, repeated, reordered or extra arguments, write grants and
// invalid operands exit 2 before stdin is read, any store is touched or
// anything binds. The listener, deadline, token and release loop are shared with
// the runtime host in oneshot_darwin.odin. The run never creates, repairs or
// writes anything. The only store access is the one read the session wrapper
// grants.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import wb "../../workboard"
import workcli "../../workcli"

WORK_SERVE_USAGE :: "usage: noko work serve --store ROOT --topic TOPIC --once\n"
WORK_SERVE_HELP :: `usage: noko work serve --store ROOT --topic TOPIC --once
Serve the committed task list of one topic on 127.0.0.1 over GraphQL. ROOT is
an absolute private work board directory and TOPIC is topic:SLUG. Both are fixed
at launch and no request can name another store or topic. Nothing is created,
repaired, written or launched. stdin carries exactly 64 lowercase hex
characters and one LF, then EOF. The request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server stops
after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Query: { workList { topic storeVersion totalRows truncated
         rows { id anchor title status revision } } }
One root field without arguments and a document of at most 8 KiB. The answer
comes from one committed snapshot, the same read as noko work list --store ROOT
--topic TOPIC --json. storeVersion is that board-wide version, so a change in
another topic can advance it. rows are the first 6 rows of the list in the same
ID order, including the anchor row. totalRows counts all rows and truncated is
true when more than 6 exist. id, storeVersion and revision are decimal strings.
A missing, empty, unregistered, unsafe or corrupt board answers with the
RESOLVER error and null data, with no read detail.
`

Work_Serve_Options :: struct {
	root:  string, // borrowed from argv
	topic: wb.Topic_ID,
}

// Match the borrowed tail literally: `--store ROOT --topic TOPIC --once`, or
// `--help`. Anything else is invalid.
work_serve_parse :: proc(tail: []string) -> (opts: Work_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 1 && tail[0] == "--help" { return {}, true, true }
	if len(tail) != 5 || tail[0] != "--store" || tail[2] != "--topic" || tail[4] != "--once" { return {}, false, false }
	topic, topic_ok := wb.topic_make(tail[3])
	if !topic_ok || !workcli.path_ok(tail[1]) { return {}, false, false }
	return Work_Serve_Options{root = tail[1], topic = topic}, false, true
}

Work_Serve :: struct {
	server:     Work_Server,
	using shot: Oneshot,
}

@(private = "file")
work_serve_close :: proc(serve: ^Work_Serve) {
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
work_mount_proc :: proc(ctx: rawptr) -> bool {
	return work_server_mount_ok(cast(^Work_Server)ctx)
}

// Entry for argv after `work` when it begins with serve.
work_serve_main :: proc(tail: []string) -> int {
	// Any --write-once token selects the separate one-edit write host. Its own
	// parser rejects mixed modes, repeats and invalid tails with exit 2.
	for tok in tail {
		if tok == "--write-once" { return work_control_main(tail) }
	}
	if work_detail_selected(tail) { return work_detail_main(tail) }
	opts, help, ok := work_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, WORK_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, WORK_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return work_serve_run(opts, start)
}

@(private = "file")
work_serve_run :: proc(opts: Work_Serve_Options, start: time.Tick) -> int {
	serve: Work_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !work_server_init(&serve.server, opts.root, opts.topic, work_read_list, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer work_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = work_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, work_mount_proc, rawptr(&serve.server),
		work_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		work_limits(), start,
	)
}
