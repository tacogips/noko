#+build darwin
package main

// Runtime mode of `noko workflow serve`:
//
//   noko workflow serve --runtime N --store ROOT --once
//
// One authenticated loopback GraphQL read of one operator-selected saved run.
// The mode is selected by a leading --runtime, after the any-position
// --catalog dispatch. Mixed modes, extra grants, duplicate flags, a missing
// --once and invalid operands exit 2 before stdin is read or anything binds.
// Order: signals and the 60 second deadline, the stdin token, the mount check,
// then the listener. The run never creates, repairs, resumes, launches or
// writes anything; the only store access is the one read the session wrapper
// grants. Every orderly exit closes the listener, releases the mount and zeroes
// the token, in the order the wrapper's release events dictate. The listener,
// deadline and release loop are shared with the work host in oneshot_darwin.odin.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import "../../../vendor/odin-graphql/graphql/transport"

RUNTIME_SERVE_USAGE :: "usage: noko workflow serve --runtime N --store ROOT --once\n"
RUNTIME_SERVE_HELP :: `usage: noko workflow serve --runtime N --store ROOT --once
Serve one confirmed session receipt on 127.0.0.1 over GraphQL. N is the run id
(a positive decimal) and ROOT an absolute private store. Nothing launches,
resumes, repairs or writes a run. stdin carries exactly 64 lowercase hex
characters and one LF, then EOF; the request sends it as
"Authorization: Bearer <secret>". On success stdout receives one line,
http://127.0.0.1:PORT/graphql. Exactly one request is served, the server
stops after 60 seconds (hard alarm at 61), and the response is at most 64 KiB.
Query: { sessionStatus { sessionId revision terminal { cause } } }
With --events after --once the one root is instead sessionEvents(after: Int! = 0,
limit: Int! = 32), one confirmed page of the committed journal as
noko session events prints it. after is 0 to 4096 and limit is 1 to 64.
With --models after --once the one root is instead sessionModels, the sealed
model choices of the run as noko workflow model inspect reports them, with no
arguments. It reads the committed prefix once and reveals no digests or paths.
One root field and a document of at most 8 KiB. sessionId and revision are
decimal strings; terminal is null for a confirmed nonterminal receipt,
otherwise its cause. A missing, denied, corrupt or stale receipt answers with
the RESOLVER error and null data, with no read detail.
`

Runtime_Serve_Options :: struct {
	run_id: u64,
	root:   string, // borrowed from argv
	events: bool, // opt-in --events mount of sessionEvents
	models: bool, // opt-in --models mount of sessionModels (runtime_models_darwin.odin)
}

// Match the borrowed tail literally: `--runtime N --store ROOT --once`, or
// `--runtime --help`. Anything else is invalid.
runtime_serve_parse :: proc(tail: []string) -> (opts: Runtime_Serve_Options, help: bool, ok: bool) {
	if len(tail) == 2 && tail[0] == "--runtime" && tail[1] == "--help" { return {}, true, true }
	events := len(tail) == 6 && tail[5] == "--events"
	models := len(tail) == 6 && tail[5] == "--models"
	if (len(tail) != 5 && !events && !models) || tail[0] != "--runtime" || tail[2] != "--store" || tail[4] != "--once" { return {}, false, false }
	id, id_ok := runhost.canonical_run_id(tail[1])
	if !id_ok || !runhost.root_spelling_ok(tail[3]) { return {}, false, false }
	return Runtime_Serve_Options{run_id = id, root = tail[3], events = events, models = models}, false, true
}

Runtime_Serve :: struct {
	server:      Runtime_Server,
	using shot:  Oneshot,
}

// Identify only a request carrying the launch bearer for this authority, then
// record it in the wrapper. The principal is the host's own read-only one.
runtime_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Runtime_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = runtime_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
runtime_serve_close :: proc(serve: ^Runtime_Serve) {
	oneshot_close(&serve.shot, &serve.server.session)
	serve.server.schema = {}
}

@(private = "file")
runtime_mount_proc :: proc(ctx: rawptr) -> bool {
	return runtime_server_mount_ok(cast(^Runtime_Server)ctx)
}

// Entry for argv after `workflow serve` when it begins with --runtime.
runtime_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := runtime_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, RUNTIME_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, RUNTIME_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	if opts.events { return events_serve_run(opts, start) }
	if opts.models { return models_serve_run(opts, start) }
	return runtime_serve_run(opts, start)
}

Events_Serve :: struct {
	server:     Events_Server,
	using shot: Oneshot,
}

@(private = "file")
events_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Events_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = events_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
events_mount_proc :: proc(ctx: rawptr) -> bool {
	return events_server_mount_ok(cast(^Events_Server)ctx)
}

@(private = "file")
events_serve_run :: proc(opts: Runtime_Serve_Options, start: time.Tick) -> int {
	serve: Events_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !events_server_init(&serve.server, opts.root, opts.run_id, events_read_confirmed, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer {
		oneshot_close(&serve.shot, &serve.server.session)
		serve.server.schema = {}
	}
	serve.session = &serve.server.session
	serve.principal = events_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, events_mount_proc, rawptr(&serve.server),
		events_server_execute_proc, rawptr(&serve.server), events_serve_identify, rawptr(&serve),
		runtime_limits(), start,
	)
}

@(private = "file")
runtime_serve_run :: proc(opts: Runtime_Serve_Options, start: time.Tick) -> int {
	serve: Runtime_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !runtime_server_init(&serve.server, opts.root, opts.run_id, runtime_read_confirmed, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer runtime_serve_close(&serve)
	serve.session = &serve.server.session
	serve.principal = runtime_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, runtime_mount_proc, rawptr(&serve.server),
		runtime_server_execute_proc, rawptr(&serve.server), runtime_serve_identify, rawptr(&serve),
		runtime_limits(), start,
	)
}
