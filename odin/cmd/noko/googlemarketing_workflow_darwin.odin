#+build darwin
package main

import "core:mem"
import "core:os"
import "core:strconv"
import "core:time"
import marketing "../../connectors/googlemarketing"
import spec "../../connectors/googlemarketing/spec"
import social "../../connectors/socialauth"
import transport "../../connectors/transport"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
googlemarketing_snapshot :: proc(args: []string, command: marketing.Command) -> int {
	if command.mode != .Saved_Preview {return 2}
	code, handled := social_workflow_preview(args, .Google_Marketing)
	return code if handled else 2
}

@(private)
googlemarketing_coordinate :: proc(preview: rh.Native_Connector_Preview) -> ([32]u8, bool) {
	if !rh.catalog_coord_valid(preview.snapshot) || !rh.catalog_id_valid(preview.step) ||
	   preview.source == {} || preview.instance == {} {return {}, false}
	preview := preview
	buffer: [rh.CATALOG_SNAPSHOT_MAX]u8
	size, valid := rh.catalog_snapshot_encode(preview.snapshot, &buffer)
	if !valid {return {}, false}
	return marketing.commitment("noko.google-marketing.coordinate.v1", string(buffer[:size]),
		string(preview.source[:]), string(preview.instance[:]), rh.NATIVE_CATALOG_OWNER, preview.step), true
}

@(private)
googlemarketing_workflow_command :: proc(view: fp.Google_Marketing_View, grant: ^rh.Google_Marketing_Grant,
                                        preview: bool) -> (marketing.Command, bool) {
	rights, valid := rh.googlemarketing_rights(view, grant, preview)
	if !valid {return {}, false}
	row := spec.get(view.operation)
	cmd := marketing.Command{id = view.operation, account = view.account, operands = view.operands, rights = rights}
	switch row.effect {
	case .Read: cmd.mode = .Read
	case .Validate: cmd.mode = .Validate
	case .Write, .Delete:
		cmd.mode = .Preview
		if !preview {
			cmd.mode = .Apply
			approval, parsed := marketing.parse_approval(grant.approval.apply, grant.approval.confirm)
			if !parsed {return {}, false}
			cmd.approval = approval
			cmd.assertions = marketing.assertions_for(view.operands)
		}
	case .Invalid, .Local_Plan: return {}, false
	}
	return cmd, marketing.valid(cmd)
}

@(private)
googlemarketing_workflow_preview :: proc(view: fp.Google_Marketing_View, grant: ^rh.Google_Marketing_Grant,
                                        preview: rh.Native_Connector_Preview) -> int {
	coordinate, pinned := googlemarketing_coordinate(preview)
	command, admitted := googlemarketing_workflow_command(view, grant, true)
	if !pinned || !admitted {return 2}
	host: marketing.Native_Host
	cancel: transport.Cancel
	gate := googlemarketing_gate(&cancel, 120*time.Second)
	home := os.get_env("HOME", context.temp_allocator)
	effect := command.mode == .Preview
	if !marketing.open_host(&host, home, false, effect, effect, gate, &cancel, context.allocator) {
		_ = marketing.close_host(&host)
		return 1
	}
	if !effect {
		_, accepted := marketing.bind(&host.host, command, coordinate, {}, true, context.allocator)
		closed := marketing.close_host(&host)
		if !closed {return 1}
		if !accepted {return 2}
		return help_write("{\"mode\":\"read-only\",\"bound\":true}\n")
	}
	out: [1024]u8
	code, result := marketing.run(&host.host, command, coordinate, {}, out[:], context.allocator)
	if !marketing.close_host(&host) {return 1}
	return googlemarketing_publish(code, result, out[:])
}

@(private)
googlemarketing_workflow_bind :: proc(view: fp.Google_Marketing_View, grant: ^rh.Google_Marketing_Grant,
                                     preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	coordinate, pinned := googlemarketing_coordinate(preview)
	command, admitted := googlemarketing_workflow_command(view, grant, false)
	if !pinned || !admitted {return {}, false}
	cancel: transport.Cancel
	gate := googlemarketing_gate(&cancel, 120*time.Second)
	home := os.get_env("HOME", context.temp_allocator)
	host: marketing.Native_Host
	if !marketing.open_host(&host, home, false, command.mode == .Apply, false, gate, &cancel, context.allocator) {
		_ = marketing.close_host(&host)
		return {}, false
	}
	bound, valid := marketing.bind(&host.host, command, coordinate, {}, fresh, context.allocator)
	if !marketing.close_host(&host) || !valid {return {}, false}
	return bound, true
}

@(private)
googlemarketing_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	if len(out) == 0 || !rh.native_service_dispatch_valid(dispatch) || dispatch.op != .Google_Marketing {
		return 0, .Refused
	}
	if !dispatch.active(dispatch.live_ctx) || !dispatch.live(dispatch.live_ctx) {return 0, .Stopped}
	view, typed := dispatch.view.(fp.Google_Marketing_View)
	grant, granted := dispatch.grant.service.(rh.Google_Marketing_Grant)
	coordinate, pinned := googlemarketing_coordinate(dispatch.connector.preview)
	if !typed || !granted || !pinned {return 0, .Refused}
	command, admitted := googlemarketing_workflow_command(view, &grant, false)
	if !admitted {return 0, .Refused}
	gate := social.Gate{dispatch.live_ctx, dispatch.live, dispatch.active, dispatch.deadline}
	cancel := (^transport.Cancel)(dispatch.cancel)
	host: marketing.Native_Host
	home := os.get_env("HOME", context.temp_allocator)
	if !marketing.open_host(&host, home, false, command.mode == .Apply, false, gate, cancel, a) {
		_ = marketing.close_host(&host)
		return 0, .Refused
	}
	launch := googlemarketing_launch(dispatch, coordinate)
	code, result := marketing.run(&host.host, command, coordinate, launch, out, a)
	if !marketing.close_host(&host) {return 0, .Lost}
	outcome := result.outcome
	if code == 0 && outcome.written > 0 && (command.mode != .Apply || outcome.durable) {return outcome.written, .Ok}
	if command.mode == .Apply && (outcome.phase != 0 || outcome.category == .Unknown || outcome.category == .Partial) {
		return 0, .Lost
	}
	if !dispatch.active(dispatch.live_ctx) {return 0, .Stopped}
	if outcome.category == .Denied || outcome.category == .Invalid {return 0, .Refused}
	return 0, .Failed
}

@(private)
googlemarketing_launch :: proc(dispatch: ^rh.Native_Dispatch, coordinate: [32]u8) -> [32]u8 {
	coordinate := coordinate
	binding := dispatch.connector
	ticket := binding.ticket
	digits: [6][20]u8
	values := [6]u64{binding.device, binding.inode, u64(ticket.run_id), u64(ticket.serial), u64(ticket.wave), u64(ticket.item)}
	text: [6]string
	for value, i in values {text[i] = strconv.write_uint(digits[i][:], value, 10)}
	return marketing.commitment("noko.google-marketing.launch.v1", string(coordinate[:]), string(binding.policy[:]),
		text[0], text[1], text[2], text[3], text[4], text[5])
}
