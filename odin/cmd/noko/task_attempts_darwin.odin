#+build darwin
package main

// Local task attempts:
//
//   noko task serve --attempts ... --once   one granted mutation over loopback
//   noko task takeover ID ...               the client of one takeover grant
//
// Only these two leading forms are selected. Operands are checked before FD 3,
// stdin, any store or a socket. The listener, deadline, token and release loop
// are those of oneshot_darwin.odin.

import "core:mem"
import "core:time"
import flowrun "../../flowrun"
import pdfcli "../../pdfcli"

TASK_USAGE :: "usage: noko task serve --attempts --store ROOT --topic TOPIC --task ID --revision R --profile local --target local --operation takeoverTask|heartbeatAttempt|reportAttempt --write --expected V --principal ACTOR --host HOST --once\n       noko task takeover ID --handover-id HID --endpoint http://127.0.0.1:PORT/graphql\n"
ATTEMPT_HELP :: TASK_USAGE + `Local operator move on one committed work board. It starts no agent or workflow.
serve reads a strict private JSON binding from the inherited pipe FD 3 and 64
lowercase hex characters plus one LF from stdin. takeover reads the same bearer
from stdin and writes the lease token and one LF to the pipe on FD 3.
Unavailable modes: packets, scheduled or trait transfers, orphan forcing,
release, clone, remote serve, manager and provider modes.
`

task_attempts_selected :: proc(tail: []string) -> bool {
	if len(tail) >= 1 && tail[0] == "takeover" {return true}
	return len(tail) >= 2 && tail[0] == "serve" && tail[1] == "--attempts"
}

task_attempts_main :: proc(tail: []string) -> int {
	if len(tail) == 2 && tail[1] == "--help" && tail[0] == "takeover" ||
	   len(tail) == 3 && tail[0] == "serve" && tail[2] == "--help" {
		return 0 if pdfcli.write_all(.Out, ATTEMPT_HELP) else 1
	}
	flowrun.native_ignore_sigpipe()
	if len(tail) >= 1 && tail[0] == "takeover" {return task_takeover_main(tail)}
	grant, ok := task_attempts_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, TASK_USAGE)
		return 2
	}
	start := time.tick_now()
	if !catalog_serve_signals() {return catalog_serve_fail("signal", 1)}
	catalog_serve_arm_backstop()
	return task_serve_run(grant, start)
}

Attempt_Serve :: struct {
	server:     Attempt_Server,
	using shot: Oneshot,
}

@(private = "file")
task_mount_proc :: proc(ctx: rawptr) -> bool {
	return attempt_server_mount_ok(cast(^Attempt_Server)ctx)
}

@(private = "file")
task_serve_run :: proc(grant: Task_Grant, start: time.Tick) -> int {
	storage: mem.Dynamic_Arena
	mem.dynamic_arena_init(&storage)
	defer mem.dynamic_arena_destroy(&storage)
	arena := mem.dynamic_arena_allocator(&storage)

	raw: [TASK_BINDING_BYTES + 1]u8
	defer mem.zero_explicit(raw_data(raw[:]), len(raw))
	n, read_ok := task_binding_read(raw[:])
	if !read_ok {return catalog_serve_fail("binding", 1)}
	g := grant
	binding, binding_ok := task_binding_decode(string(raw[:n]), &g, arena)
	if !binding_ok {return catalog_serve_fail("binding", 1)}

	serve: Attempt_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	attempt_server_init(&serve.server, grant, binding)
	defer {
		oneshot_close(&serve.shot, &serve.server.session)
		serve.server.schema = {}
	}
	serve.session = &serve.server.session
	serve.principal = attempt_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, task_mount_proc, rawptr(&serve.server),
		attempt_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		attempt_limits(), start,
	)
}
