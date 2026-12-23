#+build darwin
package main

// Manager mode of `noko workflow serve`:
//
//   noko workflow serve --manager ID --store ROOT --once --allow read
//   noko workflow serve --manager ID --store ROOT --once --allow send|replay|retry --if-revision R
//
// One authenticated loopback request on the same private resources as
// `noko workflow manager`. The launch order, one-attempt lifetime and release
// order are those of oneshot_darwin.odin. A trailing --legacy serves the
// historical manager schema of manager_messages_darwin.odin instead.

import "core:mem"
import "core:time"
import mj "../../managerjournal"
import mp "../../managerpolicy"
import pdfcli "../../pdfcli"
import runhost "../../runhost"
import "../../../vendor/odin-graphql/graphql/transport"

MANAGER_SERVE_USAGE :: "usage: noko workflow serve --manager ID --store ROOT --once --allow read|send|replay|retry [--if-revision R]\n"
MANAGER_SERVE_HELP :: `usage: noko workflow serve --manager ID --store ROOT --once --allow read
       noko workflow serve --manager ID --store ROOT --once --allow send|replay|retry --if-revision R
Serve exactly one request on 127.0.0.1 over GraphQL. stdin carries exactly 64
lowercase hex characters and one LF, then EOF; the request sends it as
"Authorization: Bearer <secret>".
Query:    managerSession(managerSessionId, afterOrder, limit)
Mutation: sendManagerMessage(input)
          replayCommunication(input)
          retryCommunicationDelivery(input)
Only the granted root is mounted.
--legacy  trailing; serve the historical input and payload shapes. With --allow
          read, --manager lookup grants an owner-wide manager read.
`

Manager_Serve_Options :: struct {
	allow:    Manager_Allow,
	root:     string,
	run_id:   u64,
	revision: u64,
	legacy:   bool,
}

manager_serve_parse :: proc(tail_all: []string) -> (opts: Manager_Serve_Options, help: bool, ok: bool) {
	if len(tail_all) == 2 && tail_all[0] == "--manager" && tail_all[1] == "--help" { return {}, true, true }
	tail := tail_all
	if len(tail) > 0 && tail[len(tail) - 1] == "--legacy" {
		opts.legacy = true
		tail = tail[:len(tail) - 1]
	}
	if (len(tail) != 7 && len(tail) != 9) || tail[0] != "--manager" || tail[2] != "--store" || tail[4] != "--once" || tail[5] != "--allow" {
		return
	}
	switch tail[6] {
	case "read": opts.allow = .Read
	case "send": opts.allow = .Send
	case "replay": opts.allow = .Replay
	case "retry": opts.allow = .Retry
	case: return
	}
	// Only the historical read may hold the owner-wide grant; its run stays zero.
	lookup := opts.legacy && opts.allow == .Read && tail[1] == MANAGER_LOOKUP
	id: u64
	id_ok := lookup
	if !lookup { id, id_ok = runhost.canonical_run_id(tail[1]) }
	if !id_ok || !runhost.root_spelling_ok(tail[3]) { return }
	opts.run_id, opts.root = id, tail[3]
	if opts.allow == .Read {
		if len(tail) != 7 { return }
	} else {
		if len(tail) != 9 || tail[7] != "--if-revision" { return }
		revision, good := mp.decimal(tail[8])
		if !good { return }
		opts.revision = revision
	}
	ok = true
	return
}

Manager_Serve :: struct {
	server:     Manager_Server,
	using shot: Oneshot,
}

@(private = "file")
manager_serve_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Manager_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = manager_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
manager_mount_proc :: proc(ctx: rawptr) -> bool {
	return manager_server_mount_ok(cast(^Manager_Server)ctx)
}

manager_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := manager_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, MANAGER_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, MANAGER_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := manager_legacy_run(opts, start) if opts.legacy else manager_serve_run(opts, start)
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
manager_serve_run :: proc(opts: Manager_Serve_Options, start: time.Tick) -> int {
	serve: Manager_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !manager_server_init(&serve.server, opts.allow, opts.root, opts.run_id, opts.revision, manager_perform, nil) {
		return catalog_serve_fail("operands", 1)
	}
	serve.server.start = start
	serve.server.faults = mj.faults_from_env()
	serve.session = &serve.server.session
	serve.principal = manager_principal(&serve.server)
	defer {
		oneshot_close(&serve.shot, &serve.server.session)
		serve.server.schema = {}
	}
	return oneshot_run(
		&serve.shot, &serve.server.session, manager_mount_proc, rawptr(&serve.server),
		manager_server_execute_proc, rawptr(&serve.server), manager_serve_identify, rawptr(&serve),
		manager_limits(), start,
	)
}

Manager_Legacy_Serve :: struct {
	server:     Manager_Legacy,
	using shot: Oneshot,
}

@(private = "file")
manager_legacy_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Manager_Legacy_Serve)ctx
	if serve == nil { return nil, false }
	serve.session = &serve.server.session
	serve.principal = manager_legacy_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
manager_legacy_mount_proc :: proc(ctx: rawptr) -> bool {
	return manager_legacy_mount_ok(cast(^Manager_Legacy)ctx)
}

@(private = "file")
manager_legacy_run :: proc(opts: Manager_Serve_Options, start: time.Tick) -> int {
	serve := new(Manager_Legacy_Serve)
	if serve == nil { return catalog_serve_fail("operands", 1) }
	defer {
		mem.zero_explicit(serve, size_of(serve^))
		free(serve)
	}
	if !manager_legacy_init(&serve.server, opts.allow, opts.root, opts.run_id, opts.revision, manager_perform, nil) {
		return catalog_serve_fail("operands", 1)
	}
	serve.server.start = start
	serve.server.faults = mj.faults_from_env()
	serve.session = &serve.server.session
	serve.principal = manager_legacy_principal(&serve.server)
	defer {
		oneshot_close(&serve.shot, &serve.server.session)
		serve.server.schema = {}
	}
	return oneshot_run(
		&serve.shot, &serve.server.session, manager_legacy_mount_proc, rawptr(&serve.server),
		manager_legacy_execute_proc, rawptr(&serve.server), manager_legacy_identify, rawptr(serve),
		manager_legacy_limits(), start,
	)
}
