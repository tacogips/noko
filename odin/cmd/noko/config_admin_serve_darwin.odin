#+build darwin
package main

// Administrative configuration mode of `noko workflow serve`. The launch order,
// one-attempt lifetime and release order live in oneshot_darwin.odin.

import "core:mem"
import "core:time"
import pdfcli "../../pdfcli"
import "../../../vendor/odin-graphql/graphql/transport"

Config_Admin_Serve :: struct {
	server:     Config_Admin_Server,
	using shot: Oneshot,
}

config_admin_identify :: proc(ctx: rawptr, headers: []transport.Header, arena: mem.Allocator) -> (rawptr, bool) {
	serve := cast(^Config_Admin_Serve)ctx
	if serve == nil {return nil, false}
	serve.session = &serve.server.session
	serve.principal = config_admin_principal(&serve.server)
	return oneshot_identify(&serve.shot, headers, arena)
}

@(private = "file")
config_admin_mount_proc :: proc(ctx: rawptr) -> bool {
	return config_admin_mount_ok(cast(^Config_Admin_Server)ctx)
}

// Entry for argv after `workflow serve` when it names --configuration-admin.
config_admin_serve_main :: proc(tail: []string) -> int {
	opts, help, ok := config_admin_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, CONFIG_ADMIN_USAGE)
		return 2
	}
	if help {return 0 if pdfcli.write_all(.Out, CONFIG_ADMIN_HELP) else 1}
	start := time.tick_now()
	if !catalog_serve_signals_cooperative() {return catalog_serve_fail("signal", 1)}
	catalog_serve_arm_backstop()
	code := config_admin_serve_run(opts, start)
	catalog_serve_signals_restore()
	if sig := catalog_serve_stopped(); sig != 0 {return 128 + int(sig)}
	return code
}

@(private = "file")
config_admin_serve_run :: proc(opts: Config_Admin_Options, start: time.Tick) -> int {
	serve := new(Config_Admin_Serve)
	if serve == nil {return catalog_serve_fail("memory", 1)}
	defer {
		mem.zero_explicit(serve, size_of(Config_Admin_Serve))
		free(serve)
	}
	if !config_admin_server_init(&serve.server, opts) {return catalog_serve_fail("operands", 1)}
	serve.server.start = start
	defer oneshot_close(&serve.shot, &serve.server.session)
	serve.session = &serve.server.session
	serve.principal = config_admin_principal(&serve.server)
	return oneshot_run(
		&serve.shot, &serve.server.session, config_admin_mount_proc, rawptr(&serve.server),
		config_admin_execute_proc, rawptr(&serve.server), config_admin_identify, rawptr(serve),
		config_admin_limits(), start,
	)
}
