#+build darwin
package main

// Launch of the console variant:
//
//   noko workflow serve --generation G --runtime N --store ROOT --console PROFILE
//
// stdin first carries one launch frame with the console read grant, then the
// ordinary control lines. An ordinary bearer line is refused. With inventory
// in the grant, descriptor 3 is the private read pipe of the replies.

import "core:mem"
import "core:net"
import "core:sync"
import "core:time"
import ch "../../consolehost"
import cv "../../consoleview"
import pdfcli "../../pdfcli"
import sa "../../servingadmission"
import "../../../vendor/odin-graphql/graphql/transport"

CONSOLE_USAGE :: "usage: noko workflow serve --generation G --runtime N --store ROOT --console PROFILE\n"

// The exact generation operands with `--console PROFILE` appended.
console_serve_parse :: proc(tail: []string) -> (opts: Generation_Serve_Options, profile: string, ok: bool) {
	if len(tail) != 8 || tail[6] != "--console" || !cv.id_ok(tail[7]) || tail[7][0] == '-' { return {}, "", false }
	parsed, help, parsed_ok := generation_serve_parse(tail[:6])
	if help || !parsed_ok { return {}, "", false }
	return parsed, tail[7], true
}

@(private = "file")
console_boot_alive :: proc(ctx: rawptr) -> bool {
	return gen_clock(cast(^Gen_Serve)ctx) < GEN_BOOT_NS
}

// Read and check the launch grant. It reads no byte past the frame, so later
// bytes stay in the pipe as control. Nothing else is read before it passes.
console_boot :: proc(console: ^Console_Host) -> bool {
	g := console.g
	payload, read := ch.frame_read(g.in_fd, console.frame[:], console_boot_alive, rawptr(g))
	if !read { return false }
	bearer: string
	// The header selects the version. A refused frame never falls back.
	if ch.is_launch_v2(payload) {
		if !ch.launch_v2_decode(payload, &console.v2) { return false }
		console.version, bearer = .V2, console.v2.bearer
	} else {
		if !ch.launch_decode(payload, &console.launch) { return false }
		console.version, bearer = .V1, console.launch.bearer
	}
	if !cv.grant_admits(console_grant(console), console.profile, g.generation, g.run_id) { return false }
	copy(g.token[:], bearer)
	return true
}

console_serve_main :: proc(tail: []string) -> int {
	opts, profile, ok := console_serve_parse(tail)
	if !ok {
		_ = pdfcli.write_all(.Err, CONSOLE_USAGE)
		return 2
	}
	start := time.tick_now()
	if !catalog_serve_signals() { return catalog_serve_fail("signal", 1) }
	catalog_serve_arm_backstop()
	return console_serve_run(opts, profile, start)
}

@(private = "file")
console_serve_run :: proc(opts: Generation_Serve_Options, profile: string, start: time.Tick) -> int {
	g: Gen_Serve
	defer mem.zero_explicit(&g, size_of(g))
	console, console_err := new(Console_Host)
	if console_err != nil { return catalog_serve_fail("memory", 1) }
	defer {
		mem.zero_explicit(console, size_of(Console_Host))
		free(console)
	}
	state, state_ok := sa.init(opts.generation)
	if !state_ok { return catalog_serve_fail("operands", 1) }
	g.st = state
	g.generation, g.root, g.run_id = opts.generation, opts.root, opts.run_id
	g.in_fd, g.out_fd = 0, 1
	g.start = start
	g.console, g.executor = rawptr(console), console_execute
	console.g, console.profile = &g, profile
	console.read, console.terminal = console_read_confirmed, console_terminal_confirmed
	if !gen_private_pipes(g.in_fd, g.out_fd) { return catalog_serve_fail("pipes", 1) }
	if !console_boot(console) { return catalog_serve_fail("grant", 1) }
	// Before any descriptor is opened, so descriptor 3 is the inherited one.
	// The version two grant always needs parent evidence.
	if console.version == .V2 || console.launch.inventory {
		if !ch.inventory_pipe_ok(ch.INVENTORY_FD, g.in_fd, g.out_fd) { return catalog_serve_fail("inventory", 1) }
		console.channel = {fd = ch.INVENTORY_FD}
	}
	inventory: ^Console_Inventory
	defer if inventory != nil {
		mem.zero_explicit(inventory, size_of(Console_Inventory))
		free(inventory)
	}
	if console.version == .V2 {
		inventory_err: mem.Allocator_Error
		inventory, inventory_err = new(Console_Inventory)
		if inventory_err != nil { return catalog_serve_fail("memory", 1) }
		console.inventory = inventory
		if !console_attach_inventory(console) { return catalog_serve_fail("publication", 1) }
	} else if !console_publish(console) {
		return catalog_serve_fail("publication", 1)
	}
	defer _ = cv.detach(&console.controller, g.generation)

	listener, port, listen_err := transport.listen(0)
	if listen_err != nil { return catalog_serve_fail("bind", 1) }
	g.listener = listener
	defer transport.close_listener(listener)
	endpoint, endpoint_err := net.bound_endpoint(listener)
	addr, is4 := endpoint.address.(net.IP4_Address)
	if endpoint_err != nil || !is4 || addr != net.IP4_Loopback || endpoint.port != port || port < 1 || port > 65535 {
		return catalog_serve_fail("bind", 1)
	}
	g.authority_len = catalog_serve_authority(g.authority[:], port)
	line: [sa.MAX_LINE]u8
	n := sa.format_ready(line[:], g.generation, port)
	sync.mutex_lock(&g.mu)
	announced := n != 0 && gen_emit_locked(&g, line[:n])
	sync.mutex_unlock(&g.mu)
	if !announced { return catalog_serve_fail("announce", 1) }

	code := gen_loop(&g)
	if g.failed { _ = catalog_serve_fail(g.reason, code) }
	return code
}
