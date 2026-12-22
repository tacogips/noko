#+build darwin
package main

// Detail modes of `noko work serve`:
//
//   noko work serve --profile show --store ROOT --topic TOPIC --task ID --once
//   noko work serve --profile lanes --store ROOT --topic TOPIC --once
//
// Each is one authenticated loopback GraphQL read of the committed detail of one
// task or of the ordered lanes of one explicitly named topic. The profile is a
// separate read-only grant and never widens into another. Missing, repeated,
// reordered or extra arguments, combined grants, write flags and invalid operands
// exit 2 before stdin is read, any store is touched or anything binds. The
// listener, deadline, token and release loop are shared with the list host in
// oneshot_darwin.odin. The original form stays list-only.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import wb "../../workboard"
import workcli "../../workcli"
import wd "../../workdetail"

WORK_SHOW_USAGE :: "usage: noko work serve --profile show --store ROOT --topic TOPIC --task ID --once\n"
WORK_LANES_USAGE :: "usage: noko work serve --profile lanes --store ROOT --topic TOPIC --once\n"

WORK_SHOW_HELP :: WORK_SHOW_USAGE +
	"Serve the committed detail of one task of one topic on 127.0.0.1 over GraphQL.\n" +
	"ROOT is an absolute private work board directory, TOPIC is topic:SLUG and ID is a\n" +
	"positive decimal task ID. All three are fixed at launch and no request can name\n" +
	"another store, topic or task. Nothing is created, repaired, written or launched.\n" +
	"stdin carries exactly 64 lowercase hex characters and one LF, then EOF. The\n" +
	"request sends it as \"Authorization: Bearer <secret>\". On success stdout receives\n" +
	"one line, http://127.0.0.1:PORT/graphql. Exactly one request is served, the\n" +
	"server stops after 60 seconds (hard alarm at 61), and the response is at most\n" +
	"64 KiB.\n" +
	"Query: { workShow(offset: 0, limit: 2) { storeVersion totalComments truncated\n" +
	"         row { id kind title status revision position depth }\n" +
	"         placements { parent position primary } comments { id body } } }\n" +
	"One root field and a document of at most 8 KiB. offset and limit page the task's\n" +
	"comments in creation order with limit 1 through 6. The optional version string\n" +
	"is required for a positive offset and must equal the current board version, so\n" +
	"a continuation never mixes two versions. The answer comes from one committed\n" +
	"snapshot, the same read as noko work show --store ROOT --topic TOPIC --json.\n" +
	"Ids, revisions, positions and storeVersion are decimal strings. A missing,\n" +
	"foreign, stale, unsafe or corrupt read answers with the RESOLVER error and null\n" +
	"data, with no read detail.\n"

WORK_LANES_HELP :: WORK_LANES_USAGE +
	"Serve the committed lanes of one topic on 127.0.0.1 over GraphQL. ROOT is an\n" +
	"absolute private work board directory and TOPIC is topic:SLUG. Both are fixed at\n" +
	"launch and no request can name another store or topic. Nothing is created,\n" +
	"repaired, written or launched. stdin carries exactly 64 lowercase hex\n" +
	"characters and one LF, then EOF. The request sends it as\n" +
	"\"Authorization: Bearer <secret>\". On success stdout receives one line,\n" +
	"http://127.0.0.1:PORT/graphql. Exactly one request is served, the server stops\n" +
	"after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.\n" +
	"Query: { workLanes(offset: 0, limit: 6) { storeVersion totalRows truncated\n" +
	"         counts { status count }\n" +
	"         rows { id kind title status revision position depth } } }\n" +
	"One root field and a document of at most 8 KiB. offset and limit page the lane\n" +
	"order of non-anchor rows with limit 1 through 6. counts lists every status with\n" +
	"its full count. The optional version string is required for a positive offset\n" +
	"and must equal the current board version. The answer comes from one committed\n" +
	"snapshot, the same read as noko work lanes --store ROOT --topic TOPIC --json.\n" +
	"Ids, revisions, positions and storeVersion are decimal strings. A missing,\n" +
	"unanchored, stale, unsafe or corrupt read answers with the RESOLVER error and\n" +
	"null data, with no read detail.\n"

Detail_Options :: struct {
	profile: wd.Profile,
	root:    string, // borrowed from argv
	topic:   wb.Topic_ID,
	task:    wb.Task_ID,
}

// Whether the leading operand selects a profile form. Anything else is the
// original list form.
work_detail_selected :: proc(tail: []string) -> bool {
	return len(tail) >= 1 && tail[0] == "--profile"
}

work_detail_usage :: proc(tail: []string) -> string {
	if len(tail) >= 2 && tail[1] == "lanes" { return WORK_LANES_USAGE }
	return WORK_SHOW_USAGE
}

// Match the borrowed tail literally. Anything else is invalid and nothing is
// inferred. The task is validated with the CLI's positive decimal rule.
work_detail_parse :: proc(tail: []string) -> (opts: Detail_Options, help: bool, ok: bool) {
	if len(tail) < 2 || tail[0] != "--profile" { return {}, false, false }
	profile, profile_ok := wd.profile_parse(tail[1])
	if !profile_ok { return {}, false, false }
	opts.profile = profile
	if len(tail) == 3 && tail[2] == "--help" { return opts, true, true }
	switch profile {
	case .Show:
		if len(tail) != 9 || tail[2] != "--store" || tail[4] != "--topic" || tail[6] != "--task" || tail[8] != "--once" { return {}, false, false }
		task, task_ok := workcli.parse_task_id(tail[7])
		if !task_ok { return {}, false, false }
		opts.task = task
	case .Lanes:
		if len(tail) != 7 || tail[2] != "--store" || tail[4] != "--topic" || tail[6] != "--once" { return {}, false, false }
	}
	topic, topic_ok := wb.topic_make(tail[5])
	if !topic_ok || !workcli.path_ok(tail[3]) { return {}, false, false }
	opts.root, opts.topic = tail[3], topic
	return opts, false, true
}

Detail_Serve :: struct {
	server:     Detail_Server,
	using shot: Oneshot,
}

@(private = "file")
detail_serve_close :: proc(serve: ^Detail_Serve) {
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
detail_mount_proc :: proc(ctx: rawptr) -> bool {
	return detail_server_mount_ok(cast(^Detail_Server)ctx)
}

// Entry for argv after `work serve` when it begins with --profile.
work_detail_main :: proc(tail: []string) -> int {
	opts, help, ok := work_detail_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, work_detail_usage(tail))
		return 2
	}
	if help {
		text := WORK_SHOW_HELP if opts.profile == .Show else WORK_LANES_HELP
		return 0 if pdfcli.write_all(.Out, text) else 1
	}
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return work_detail_run(opts, start)
}

@(private = "file")
work_detail_run :: proc(opts: Detail_Options, start: time.Tick) -> int {
	serve: Detail_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !detail_server_init(&serve.server, opts.profile, opts.root, opts.topic, opts.task, detail_read, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer detail_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = detail_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, detail_mount_proc, rawptr(&serve.server),
		detail_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		work_limits(), start,
	)
}
