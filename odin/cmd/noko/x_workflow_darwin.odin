package main

import "core:mem"
import "core:time"
import "../../connectors/x"
import fp "../../flowplan"
import xs "../../connectors/x/spec"
import "../../pdfcli"
import rh "../../runhost"

@(private)
x_workflow_preview :: proc(view: fp.X_View, grant: ^rh.X_Grant, pinned: rh.Native_Connector_Preview) -> int {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	allocator := mem.dynamic_arena_allocator(&scratch)
	command, valid := rh.x_workflow_command(view, grant, true, allocator)
	preview, selected := rh.x_saved_preview_commitment(pinned, view, grant)
	if !valid || !selected {return 2}
	host: X_CLI_Host
	if !x_cli_open(&host, command.operands.timeout_ms, command.origin, command.credential,
		command.verb == .Plan, command.verb == .Plan, allocator, x_cli_local(command), anchor = x_cli_local_input(command) || len(command.memory_refs) != 0) {
		_ = x_cli_close(&host)
		return 1
	}
	result_buf: [8192]u8
	code, outcome := x.execute(&host.effects, command, result_buf[:], allocator, preview)
	n := outcome.written
	if !x_cli_close(&host) {return 1}
	if n > 0 && !pdfcli.write_all(.Out, string(result_buf[:n])) {return 1}
	return code
}

@(private)
x_workflow_bind :: proc(view: fp.X_View, grant: ^rh.X_Grant, pinned: rh.Native_Connector_Preview,
                        fresh: bool) -> ([32]u8, bool) {
	return x_workflow_bind_pinned(view, grant, pinned, {}, fresh)
}

@(private)
x_workflow_bind_pinned :: proc(view: fp.X_View, grant: ^rh.X_Grant, pinned: rh.Native_Connector_Preview,
                              launch: [32]u8, fresh: bool) -> ([32]u8, bool) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	allocator := mem.dynamic_arena_allocator(&scratch)
	command, valid := rh.x_workflow_command(view, grant, false, allocator)
	preview, selected := rh.x_saved_preview_commitment(pinned, view, grant)
	if !valid || !selected {return {}, false}
	host: X_CLI_Host
	if !x_cli_open(&host, command.operands.timeout_ms, command.origin, command.credential,
		command.verb == .Apply, false, allocator, x_cli_local(command), anchor = x_cli_local_input(command) || len(command.memory_refs) != 0) {
		_ = x_cli_close(&host)
		return {}, false
	}
	binding, checked := x.bind_workflow(&host.effects, command, preview, launch, fresh, allocator)
	if !x_cli_close(&host) {return {}, false}
	return binding, checked
}

@(private)
x_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	view, grant, matched := rh.x_dispatch_parts(dispatch)
	if !matched {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) || !dispatch.live(dispatch.live_ctx) ||
	   time.tick_diff(time.tick_now(), dispatch.deadline) <= 0 {return 0, .Refused}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, allocator, allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	command, valid := rh.x_workflow_command(view, &grant, false, a)
	if !valid {return 0, .Refused}
	host: X_CLI_Host
	if !x_cli_open(&host, command.operands.timeout_ms, command.origin, command.credential,
		command.verb == .Apply, false, a, x_cli_local(command), anchor = xs.get(command.id).effect == .Stream || x_cli_local_input(command) || len(command.memory_refs) != 0) {
		_ = x_cli_close(&host)
		return 0, .Refused
	}
	n, result := rh.x_workflow_dispatch(&host.effects, dispatch, out, allocator)
	if !x_cli_close(&host) {return 0, .Lost}
	return n, result
}
