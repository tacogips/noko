#+build darwin
package main

import "core:fmt"
import "core:mem"
import fp "../../flowplan"
import rh "../../runhost"
import tt "../../connectors/tiktokbusiness"
import spec "../../connectors/tiktokbusiness/spec"

@(private)
tiktokbusiness_workflow_snapshot :: proc(command: tt.Command) -> int {
	command := command
	return with_service_step(command.snapshot, command.step, &command, tiktokbusiness_workflow_visit)
}

@(private)
tiktokbusiness_workflow_visit :: proc(user: rawptr, preview: rh.Native_Connector_Preview, op: fp.Native_Op, raw: fp.Native_View) -> int {
	command := (^tt.Command)(user)
	view, typed := raw.(fp.TikTok_Business_View)
	if !typed || op != .TikTok_Business || view.operation != command.id || view.account != command.account {
		return tiktokbusiness_error(3)
	}
	grant := rh.TikTok_Business_Grant{operation = command.id, account = command.account}
	if command.app_account != "" {
		grant.rights.related[0] = {spec.get(command.id).name, command.app_account}
		grant.rights.related_count = 1
	}
	if command.file_grant != "" {
		grant.rights.read.paths[0] = command.file_grant
		grant.rights.read.count = 1
	}
	return tiktokbusiness_workflow_preview(view, &grant, preview)
}

@(private)
tiktokbusiness_preview_digest :: proc(input: rh.Native_Connector_Preview) -> ([32]u8, bool) {
	if !rh.catalog_coord_valid(input.snapshot) || !rh.catalog_id_valid(input.step) ||
	   input.source == {} || input.instance == {} {return {}, false}
	p := input
	sequence := u64be(p.snapshot.sequence)
	return tt.commitment("noko.tiktok-business.saved-preview.v1", {
		rh.NATIVE_CATALOG_OWNER, string(p.snapshot.authority[:]), p.snapshot.id,
		string((cast(^[8]u8)&sequence)[:]), string(p.source[:]), string(p.instance[:]), p.step,
	}), true
}

@(private)
tiktokbusiness_view_command :: proc(view: fp.TikTok_Business_View, grant: ^rh.TikTok_Business_Grant, preview: bool) -> (tt.Command, bool) {
	if !rh.tiktokbusiness_workflow_rights(view, grant, preview) {return {}, false}
	row := spec.get(view.operation)
	cmd := tt.Command{id = view.operation, account = view.account, grant = row.name, operands = view.operands, mode = .Read}
	if grant.rights.related_count == 1 {
		cmd.app_account, cmd.app_grant = grant.rights.related[0].account, grant.rights.related[0].operation
	}
	if grant.rights.read.count == 1 {cmd.input, cmd.file_grant = grant.rights.read.paths[0], grant.rights.read.paths[0]}
	if row.role == .Writer {
		cmd.mode = .Preview if preview else .Apply
		if !preview {
			cmd.confirm_status = grant.approval.assertions.status
			if !tt.hex_decode(grant.approval.apply, cmd.approval.id[:]) ||
			   !tt.hex_decode(grant.approval.confirm, cmd.approval.confirm[:]) {return {}, false}
		}
	}
	return cmd, true
}

@(private)
tiktokbusiness_workflow_preview :: proc(view: fp.TikTok_Business_View, grant: ^rh.TikTok_Business_Grant,
                                       preview: rh.Native_Connector_Preview) -> int {
	cmd, checked := tiktokbusiness_view_command(view, grant, true)
	proof, pinned := tiktokbusiness_preview_digest(preview)
	if !checked || !pinned {return tiktokbusiness_error(3)}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	host: TikTok_Business_Host
	write := cmd.mode == .Preview
	preview_account := cmd.account if write else ""
	if !tiktokbusiness_open(&host, false, write, cmd.input != "", nil, a, preview_account = preview_account) {
		return tiktokbusiness_error(3)
	}
	request := tt.Request{command = cmd, preview = proof}
	if !write {
		allowed := tt.preview_read_saved(&host.family, request, a)
		if !tiktokbusiness_close(&host) {return tiktokbusiness_error(1)}
		if !allowed {return tiktokbusiness_error(3)}
		return help_write("TikTok Business read preview authorized for the pinned step.\n")
	}
	out: [1024]u8
	n, result := tt.run(&host.family, request, out[:], a)
	return tiktokbusiness_display(n, result, out[:], tiktokbusiness_close(&host))
}

@(private)
tiktokbusiness_workflow_bind :: proc(view: fp.TikTok_Business_View, grant: ^rh.TikTok_Business_Grant,
                                    preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	cmd, checked := tiktokbusiness_view_command(view, grant, false)
	proof, pinned := tiktokbusiness_preview_digest(preview)
	if !checked || !pinned {return {}, false}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	host: TikTok_Business_Host
	if !tiktokbusiness_open(&host, false, cmd.mode == .Apply, cmd.input != "", nil, a) {return {}, false}
	value, ok := tt.bind_saved(&host.family, {command = cmd, preview = proof}, fresh, a)
	closed := tiktokbusiness_close(&host)
	if !ok || !closed {return {}, false}
	return value, true
}

@(private)
tiktokbusiness_workflow_run :: proc(work: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if len(out) < 512 || !rh.native_service_dispatch_valid(work) ||
	   work.op != .TikTok_Business || work.service_binding == {} {return 0, .Refused}
	view, typed := work.view.(fp.TikTok_Business_View)
	grant, granted := work.grant.service.(rh.TikTok_Business_Grant)
	if !typed || !granted {return 0, .Refused}
	command, valid := tiktokbusiness_view_command(view, &grant, false)
	preview, pinned := tiktokbusiness_preview_digest(work.connector.preview)
	if !valid || !pinned {return 0, .Refused}
	if !work.active(work.live_ctx) || !work.live(work.live_ctx) {return 0, .Stopped}
	d := work.connector
	coordinate: [192]u8
	numeric := fmt.bprintf(coordinate[:], "%d/%d/%d/%d/%d/%d/%d",
		d.device, d.inode, d.ticket.run_id, d.ticket.serial, d.ticket.step, d.ticket.wave, d.ticket.item)
	launch := tt.commitment("noko.tiktok-business.saved-launch.v1", {
		string(preview[:]), string(d.policy[:]), numeric, string(work.service_binding[:]),
	})
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	host: TikTok_Business_Host
	if !tiktokbusiness_open(&host, false, command.mode == .Apply, command.input != "", work, a) {return 0, .Refused}
	n, outcome := tt.run_saved(&host.family, {command = command, preview = preview, launch = launch}, work.service_binding, out, allocator)
	if !tiktokbusiness_close(&host) {return 0, .Lost}
	if outcome.category == .Complete && n > 0 && (command.mode == .Read || outcome.durable) {return n, .Ok}
	switch outcome.category {
	case .Invalid, .Denied: return 0, .Refused
	case .Unsent: return 0, .Stopped
	case .Rejected: return 0, .Failed
	case .Pending, .Partial, .Unknown, .Complete: return 0, .Lost
	}
	return 0, .Lost
}
