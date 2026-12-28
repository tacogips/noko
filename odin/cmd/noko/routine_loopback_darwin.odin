#+build darwin
package main

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import "../../../vendor/odin-graphql/graphql/transport"

@(private = "file")
routine_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	server := cast(^Routine_Server)ctx
	if server == nil { return nil, false }
	server.shot.session = &server.session
	server.shot.principal = routine_principal(server)
	principal, ok := oneshot_identify(&server.shot, headers, arena)
	server.identity.authenticated = ok
	return principal, ok
}

@(private = "file")
routine_mount_proc :: proc(ctx: rawptr) -> bool {
	return routine_server_mount_ok(cast(^Routine_Server)ctx)
}

routine_serve_main :: proc(tail: []string) -> int {
	launch, help, ok := routine_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, ROUTINE_SERVE_USAGE)
		return 2
	}
	if help { return 0 if pdfcli.write_all(.Out, ROUTINE_SERVE_HELP) else 1 }
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	code := routine_serve_run(launch, start)
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 { return 128 + int(sig) }
	return code
}

@(private = "file")
routine_serve_run :: proc(launch: Routine_Launch, start: time.Tick) -> int {
	server: Routine_Server
	routine_server_init(&server, launch)
	defer mem.zero_explicit(&server, size_of(server))
	server.shot.session = &server.session
	server.shot.principal = routine_principal(&server)
	defer oneshot_close(&server.shot, &server.session)
	return oneshot_run(
		&server.shot, &server.session, routine_mount_proc, rawptr(&server),
		routine_server_execute_proc, rawptr(&server), routine_identify, rawptr(&server),
		routine_limits(), start, routine_secret_read, rawptr(&server),
	)
}
