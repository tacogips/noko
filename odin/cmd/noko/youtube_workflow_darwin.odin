package main

import "core:mem"
import "core:os"
import "core:time"
import sa "../../connectors/socialauth"
import transport "../../connectors/transport"
import youtube "../../connectors/youtube"
import spec "../../connectors/youtube/spec"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
youtube_workflow_hooks := rh.YouTube_Workflow_Hooks{
	preview = youtube_workflow_preview,
	bind = youtube_workflow_bind,
	run = youtube_workflow_run,
}

@(private)
youtube_snapshot_preview :: proc(command: spec.Command) -> int {
	borrow := command
	return with_service_step(command.snapshot, command.step, &borrow, youtube_snapshot_visit)
}

@(private = "file")
youtube_snapshot_visit :: proc(raw: rawptr, coordinate: rh.Native_Connector_Preview,
                              op: fp.Native_Op, selected: fp.Native_View) -> int {
	if op != .YouTube {return 2}
	view, typed := selected.(fp.YouTube_View)
	command := (^spec.Command)(raw)
	if !typed || view.operation != command.id || view.account != command.account {return 2}
	grant := rh.YouTube_Grant{operation = command.id, account = command.account}
	grant.rights.reader_account, grant.rights.reader_grant = command.reader, command.reader_grant
	if command.read_grant != "" {
		grant.rights.read.count, grant.rights.read.paths[0] = 1, command.read_grant
	}
	if command.related_operation != "" {
		grant.rights.related_count = 1
		grant.rights.related[0] = {command.related_operation, command.related_account}
	}
	return youtube_workflow_hooks.preview(view, &grant, coordinate)
}

@(private)
youtube_coordinate :: proc(coordinate: rh.Native_Connector_Preview) -> ([32]byte, bool) {
	c := coordinate
	if !rh.catalog_coord_valid(c.snapshot) || !rh.catalog_id_valid(c.step) ||
	   c.source == {} || c.instance == {} {return {}, false}
	sequence := i64le(c.snapshot.sequence)
	return youtube.commitment({"noko.youtube.catalog.v1", rh.NATIVE_CATALOG_OWNER,
		string(c.snapshot.authority[:]), c.snapshot.id, string(mem.ptr_to_bytes(&sequence)),
		string(c.source[:]), string(c.instance[:]), c.step}), true
}

@(private)
youtube_workflow_preview :: proc(view: fp.YouTube_View, grant: ^rh.YouTube_Grant,
                                coordinate: rh.Native_Connector_Preview) -> int {
	command, allowed := rh.youtube_workflow_command(view, grant, true)
	seal, selected := youtube_coordinate(coordinate)
	if !allowed || !selected {return 2}
	local: youtube.Local
	a := context.allocator
	deadline := time.tick_add(time.tick_now(), 120*time.Second)
	journal := command.mode == .Plan
	if !youtube.open_local(&local, os.get_env("HOME", context.temp_allocator), deadline,
	                       &youtube_cancel, {}, false, journal, journal, a) {
		_ = youtube.close_local(&local)
		return 1
	}
	return youtube_preview_opened(&local, command, seal)
}

@(private)
youtube_preview_opened :: proc(local: ^youtube.Local, command: spec.Command, seal: [32]byte) -> int {
	out: [2048]byte
	code, result := youtube.saved_preview(&local.host, command, seal, out[:], context.allocator)
	if code == 0 {
		text := string(out[:result.written]) if result.written != 0 else
			"YouTube read step validated. Launch requires its exact connector grant.\n"
		code = help_write(text)
	}
	return youtube_close_exit(local, code)
}

@(private)
youtube_workflow_bind :: proc(view: fp.YouTube_View, grant: ^rh.YouTube_Grant,
                             coordinate: rh.Native_Connector_Preview, fresh: bool) -> ([32]byte, bool) {
	command, allowed := rh.youtube_workflow_command(view, grant, false)
	seal, selected := youtube_coordinate(coordinate)
	if !allowed || !selected {return {}, false}
	local: youtube.Local
	a := context.allocator
	deadline := time.tick_add(time.tick_now(), 120*time.Second)
	if !youtube.open_local(&local, os.get_env("HOME", context.temp_allocator), deadline,
	                       &youtube_cancel, {}, false, command.mode == .Apply, false, a) {
		_ = youtube.close_local(&local)
		return {}, false
	}
	binding, valid := youtube.saved_bind(&local.host, command, seal, fresh, a)
	closed := youtube.close_local(&local)
	return binding, valid && closed
}

@(private)
youtube_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []byte, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if len(out) == 0 || !rh.native_service_dispatch_valid(dispatch) || dispatch.op != .YouTube {
		return 0, .Refused
	}
	view, typed := dispatch.view.(fp.YouTube_View)
	grant, granted := dispatch.grant.service.(rh.YouTube_Grant)
	if !typed || !granted {return 0, .Refused}
	command, allowed := rh.youtube_workflow_command(view, &grant, false)
	coordinate, selected := youtube_coordinate(dispatch.connector.preview)
	if !allowed || !selected {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) || !dispatch.live(dispatch.live_ctx) {return 0, .Stopped}
	launch := youtube_launch(dispatch.connector, coordinate)
	// Full liveness is checked outside family locks. Inside the family
	// account and journal calls use the host's nonblocking fence.
	gate := sa.Gate{dispatch.live_ctx, dispatch.active, dispatch.active, dispatch.deadline}
	local: youtube.Local
	journal := command.mode == .Apply || command.id == .Collect
	if !youtube.open_local(&local, os.get_env("HOME", context.temp_allocator), dispatch.deadline,
	                       (^transport.Cancel)(dispatch.cancel), gate, false, journal, command.id == .Collect, allocator) {
		_ = youtube.close_local(&local)
		return 0, .Refused
	}
	code, result := youtube.saved_run(&local.host, command, coordinate, launch, out, allocator)
	closed := youtube.close_local(&local)
	if !closed || result.category == .Unknown || result.category == .Pending ||
	   (result.category == .Partial || result.durable && code != 0) && command.mode == .Apply {return 0, .Lost}
	if code == 0 && result.written > 0 && result.category == .Complete &&
	   (command.mode != .Apply || result.durable) && dispatch.live(dispatch.live_ctx) {
		return result.written, .Ok
	}
	if !dispatch.active(dispatch.live_ctx) {
		return 0, .Lost if result.durable && command.mode == .Apply else .Stopped
	}
	if result.category == .Denied || result.category == .Invalid {return 0, .Refused}
	return 0, .Failed
}

@(private = "file")
youtube_launch :: proc(dispatch: rh.Native_Connector_Dispatch, coordinate: [32]byte) -> [32]byte {
	d, c := dispatch, coordinate
	device, inode := u64le(d.device), u64le(d.inode)
	run_id, serial := u64le(d.ticket.run_id), u64le(d.ticket.serial)
	return youtube.commitment({"noko.youtube.launch.v1", string(c[:]), string(d.policy[:]),
		string(mem.ptr_to_bytes(&device)), string(mem.ptr_to_bytes(&inode)),
		string(mem.ptr_to_bytes(&run_id)), string(mem.ptr_to_bytes(&serial))})
}
