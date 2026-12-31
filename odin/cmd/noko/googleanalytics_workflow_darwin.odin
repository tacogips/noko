#+build darwin
package main

import "core:mem"
import "core:time"
import ga "../../connectors/googleanalytics"
import effects "../../connectors/soceffects"
import spec "../../connectors/googleanalytics/spec"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
googleanalytics_coordinate :: proc(input: rh.Native_Connector_Preview) -> ([32]u8, bool) {
	coordinate := input
	storage: [rh.CATALOG_SNAPSHOT_MAX]u8
	count, ok := rh.catalog_snapshot_encode(coordinate.snapshot, &storage)
	if !ok || coordinate.snapshot.authority == {} || coordinate.source == {} || coordinate.instance == {} ||
	   !rh.catalog_id_valid(coordinate.step) {
		return {}, false
	}
	return ga.digest({"noko.googleanalytics.saved-preview.v1", string(storage[:count]), string(coordinate.source[:]),
		string(coordinate.instance[:]), rh.NATIVE_CATALOG_OWNER, coordinate.step}), true
}

@(private)
googleanalytics_saved_command :: proc(view: fp.Google_Analytics_View, grant: ^rh.Google_Analytics_Grant,
                                       preview: bool) -> (ga.Command, bool) {
	if !rh.googleanalytics_workflow_rights(view, grant, preview) do return {}, false
	row := spec.get(view.operation)
	command := ga.Command{mode = .Read, id = view.operation, account = view.account, operands = view.operands}
	command.deletion = row.effect == .Delete
	if row.effect != .Read {
		command.mode = .Plan if preview else .Apply
		command.assertion = grant.approval.assertions.name
		if !preview && (!ga.parse_hex(grant.approval.apply, command.approval.id[:]) ||
		                !ga.parse_hex(grant.approval.confirm, command.approval.confirm[:])) {
			return {}, false
		}
	}
	return command, true
}

@(private)
googleanalytics_workflow_preview :: proc(view: fp.Google_Analytics_View, grant: ^rh.Google_Analytics_Grant,
                                          preview: rh.Native_Connector_Preview) -> int {
	cmd, ok := googleanalytics_saved_command(view, grant, true)
	coordinate, pinned := googleanalytics_coordinate(preview)
	if !ok || !pinned do return 2
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	if !ga.preflight(cmd, a) do return 2
	h: Google_Analytics_Host
	effect := cmd.mode == .Plan
	opened := googleanalytics_open(&h, a, false, effect, effect, time.tick_add(time.tick_now(), 30*time.Second))
	out: [4096]u8
	n, code := 0, 3
	if opened && effect {
		result: effects.Outcome
		code, result = ga.run(&h.host, cmd, coordinate, {}, out[:], context.allocator)
		n = result.written
	} else if opened {
		binding, admitted := ga.bind_saved(&h.host, cmd, coordinate, {}, true, context.allocator)
		if admitted && binding != {} {
			n, code = copy(out[:], "{\"category\":\"Ready\",\"effect\":\"read\"}\n"), 0
		}
	}
	if !googleanalytics_close(&h) do return 1
	if n != 0 && help_write(string(out[:n])) != 0 do return 1
	return code
}

@(private)
googleanalytics_workflow_bind :: proc(view: fp.Google_Analytics_View, grant: ^rh.Google_Analytics_Grant,
                                       preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	cmd, ok := googleanalytics_saved_command(view, grant, false)
	coordinate, pinned := googleanalytics_coordinate(preview)
	if !ok || !pinned do return {}, false
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	if !ga.preflight(cmd, a) do return {}, false
	h: Google_Analytics_Host
	opened := googleanalytics_open(&h, a, false, false, cmd.mode != .Read, time.tick_add(time.tick_now(), 30*time.Second))
	bound: [32]u8
	valid := false
	if opened {
		bound, valid = ga.bind_saved(&h.host, cmd, coordinate, {}, fresh, context.allocator)
	}
	closed := googleanalytics_close(&h)
	return bound, closed && valid
}

@(private)
googleanalytics_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	if len(out) == 0 || !rh.native_service_dispatch_valid(dispatch) ||
	   dispatch.op != .Google_Analytics {
		return 0, .Refused
	}
	view, viewed := dispatch.view.(fp.Google_Analytics_View)
	right, granted := dispatch.grant.service.(rh.Google_Analytics_Grant)
	cmd, valid := googleanalytics_saved_command(view, &right, false)
	pinned := dispatch.connector
	coordinate, known := googleanalytics_coordinate(pinned.preview)
	if !viewed || !granted || !valid || !known || !ga.preflight(cmd, a) do return 0, .Refused
	if !dispatch.live(dispatch.live_ctx) || !dispatch.active(dispatch.live_ctx) do return 0, .Stopped
	device, inode := u64be(pinned.device), u64be(pinned.inode)
	run_id, serial := u64be(pinned.ticket.run_id), u64be(pinned.ticket.serial)
	launch := ga.digest({"noko.googleanalytics.saved-dispatch.v1", string(coordinate[:]), string(pinned.policy[:]),
		string((cast(^[8]u8)&device)[:]), string((cast(^[8]u8)&inode)[:]),
		string((cast(^[8]u8)&run_id)[:]), string((cast(^[8]u8)&serial)[:])})
	h: Google_Analytics_Host
	opened := googleanalytics_open(&h, a, false, false, cmd.mode != .Read, dispatch.deadline)
	if !opened {
		_ = googleanalytics_close(&h)
		return 0, .Refused
	}
	binding, sealed := ga.bind_saved(&h.host, cmd, coordinate, {}, true, a)
	if !sealed || binding == {} {
		_ = googleanalytics_close(&h)
		return 0, .Refused
	}
	h.dispatch_ctx, h.dispatch_live, h.dispatch_active = dispatch.live_ctx, dispatch.live, dispatch.active
	code, result := ga.run(&h.host, cmd, coordinate, launch, out, a)
	active := dispatch.active(dispatch.live_ctx)
	if !googleanalytics_close(&h) || !active do return 0, .Lost
	if result.category == .Complete && code == 0 && (cmd.mode == .Read || result.durable) do return result.written, .Ok
	switch result.category {
	case .Complete, .Unknown, .Partial, .Pending: return 0, .Lost
	case .Denied, .Invalid: return 0, .Refused
	case .Unsent: return 0, .Stopped
	case .Rejected: return 0, .Failed
	}
	return 0, .Lost
}

@(private)
googleanalytics_saved_preview :: proc(cmd: ga.Command) -> int {
	local := cmd
	return with_service_step(cmd.snapshot, cmd.step, &local, googleanalytics_visit_saved)
}

@(private)
googleanalytics_visit_saved :: proc(ctx: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op, value: fp.Native_View) -> int {
	if ctx == nil || op != .Google_Analytics do return 2
	cmd := (^ga.Command)(ctx)
	view, typed := value.(fp.Google_Analytics_View)
	if !typed || view.account != cmd.account || view.operation != cmd.id do return 2
	grant := rh.Google_Analytics_Grant{operation = cmd.id, account = cmd.account}
	return googleanalytics_workflow_preview(view, &grant, preview)
}

@(private)
googleanalytics_workflow_hooks :: proc() -> rh.Google_Analytics_Workflow_Hooks {
	return {googleanalytics_workflow_preview, googleanalytics_workflow_bind, googleanalytics_workflow_run}
}
