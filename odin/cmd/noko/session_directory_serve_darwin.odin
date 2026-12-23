#+build darwin
package main

// Session directory mode of `noko workflow serve`:
//
//   noko workflow serve --session-directory --store ROOT --once
//
// One authenticated loopback GraphQL read of the confirmed runs of one private
// store. Any mixture with another mode, an extra operand or a missing --once
// exits 2 before stdin is read, the store is touched or anything binds. The
// listener, deadline, token and release loop are shared in oneshot_darwin.odin.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import runhost "../../runhost"

DIRECTORY_SERVE_USAGE :: "usage: noko workflow serve --session-directory --store ROOT --once\n"

directory_serve_parse :: proc(tail: []string) -> (root: string, ok: bool) {
	if len(tail) != 4 || tail[0] != "--session-directory" || tail[1] != "--store" || tail[3] != "--once" { return "", false }
	if !runhost.root_spelling_ok(tail[2]) { return "", false }
	return tail[2], true
}

Directory_Serve :: struct {
	server:     Directory_Server,
	using shot: Oneshot,
}

@(private = "file")
directory_mount_proc :: proc(ctx: rawptr) -> bool {
	return directory_server_mount_ok(cast(^Directory_Server)ctx)
}

session_directory_serve_main :: proc(tail: []string) -> int {
	root, ok := directory_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, DIRECTORY_SERVE_USAGE)
		return 2
	}
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()

	serve: Directory_Serve
	defer mem.zero_explicit(&serve, size_of(serve))
	if !directory_server_init(&serve.server, root, directory_read_confirmed, nil) {
		return catalog_serve_fail("operands", 1)
	}
	defer {
		oneshot_close(&serve.shot, &serve.server.session)
		serve.server.schema = {}
	}
	serve.session = &serve.server.session
	serve.principal = directory_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, directory_mount_proc, rawptr(&serve.server),
		directory_server_execute_proc, rawptr(&serve.server), oneshot_identify, rawptr(&serve.shot),
		runtime_limits(), start,
	)
}
