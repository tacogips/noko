package runhost

import "core:crypto/hash"
import "core:mem"
import "core:reflect"
import "core:time"
import fp "../flowplan"
import "../connectors/x"
import spec "../connectors/x/spec"
import soc "../connectors/soceffects"
import transport "../connectors/transport"

x_workflow_command :: proc(view: fp.X_View, grant: ^X_Grant, preview: bool) -> (x.Command, bool) {
	if !x_workflow_rights(view, grant, preview) {return {}, false}
	cmd := x.Command{verb = .Read, id = view.operation, account = view.account, origin = .X, credential = .Bearer,
		reader_account = grant.rights.reader_account, operands = view.operands, primary = grant.primary}
	if cmd.primary == {} {cmd.primary = spec.operation_right(view.operation)}
	if spec.needs_approval(&cmd.operands) {
		if preview {
			cmd.verb = .Plan
		} else {
			approval, parsed := x.workflow_approval(grant.approval.apply, grant.approval.confirm)
			if !parsed {return {}, false}
			cmd.verb, cmd.approval = .Apply, approval
		}
	}
	return cmd, true
}

@(private)
x_hash_field :: proc(h: ^hash.Context, bytes: []u8) {
	width := u64le(len(bytes))
	hash.update(h, (cast(^[8]u8)&width)[:])
	hash.update(h, bytes)
}

x_preview_commitment :: proc(input: Native_Connector_Preview) -> (soc.Digest, bool) {
	c := input
	if !catalog_coord_valid(c.snapshot) || !catalog_id_valid(c.step) || c.source == {} || c.instance == {} {return {}, false}
	snapshot: [CATALOG_SNAPSHOT_MAX]u8
	n, encoded := catalog_snapshot_encode(c.snapshot, &snapshot)
	if !encoded {return {}, false}
	h: hash.Context
	hash.init(&h, .SHA256)
	x_hash_field(&h, transmute([]u8)string("noko.x.snapshot.v1"))
	x_hash_field(&h, snapshot[:n])
	x_hash_field(&h, c.source[:])
	x_hash_field(&h, c.instance[:])
	x_hash_field(&h, transmute([]u8)string(NATIVE_CATALOG_OWNER))
	x_hash_field(&h, transmute([]u8)c.step)
	out: soc.Digest
	hash.final(&h, out[:])
	return out, out != {}
}

x_launch_commitment :: proc(input: Native_Connector_Dispatch) -> (soc.Digest, bool) {
	d := input
	ticket := d.ticket
	preview, ok := x_preview_commitment(d.preview)
	if !ok || d.inode == 0 || d.policy == {} || ticket.run_id == 0 || ticket.serial == 0 ||
	   ticket.wave != 0 || ticket.item != 0 {return {}, false}
	coordinates := [5]u64le{u64le(d.device), u64le(d.inode), u64le(ticket.run_id), u64le(ticket.step), u64le(ticket.serial)}
	h: hash.Context
	hash.init(&h, .SHA256)
	x_hash_field(&h, transmute([]u8)string("noko.x.dispatch.v1"))
	x_hash_field(&h, preview[:])
	x_hash_field(&h, d.policy[:])
	x_hash_field(&h, (cast(^[40]u8)&coordinates)[:])
	out: soc.Digest
	hash.final(&h, out[:])
	return out, out != {}
}

// Inspect the active arms before selecting the family. Older shared hosts
// have neither X arm, so the same boundary rejects them before account I/O.
x_dispatch_parts :: proc(d: ^Native_Dispatch) -> (fp.X_View, X_Grant, bool) {
	if d == nil || d.grant == nil || !native_service_dispatch_valid(d) || fp.native_op_name(d.op) != "x" {return {}, {}, false}
	view, view_ok := reflect.get_union_variant(d.view).(fp.X_View)
	grant, grant_ok := reflect.get_union_variant(d.grant.service).(X_Grant)
	return view, grant, view_ok && grant_ok
}

// The central union and selector admit the X view and grant before this
// typed dispatch helper runs. Keep store and account liveness distinct.
x_workflow_dispatch :: proc(env: ^x.Environment, dispatch: ^Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, Native_Result) {
	if env == nil || env.account == nil || len(out) < 512 || !native_service_dispatch_valid(dispatch) {
		return 0, .Refused
	}
	view, grant, matched := x_dispatch_parts(dispatch)
	if !matched {return 0, .Refused}
	cmd, allowed := x_workflow_command(view, &grant, false)
	if !allowed {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) || transport.cancelled((^transport.Cancel)(dispatch.cancel)) ||
	   time.tick_diff(time.tick_now(), dispatch.deadline) <= 0 {return 0, .Stopped}
	if !dispatch.live(dispatch.live_ctx) {return 0, .Refused}
	preview, pinned := x_preview_commitment(dispatch.connector.preview)
	launch, bound := x_launch_commitment(dispatch.connector)
	if !pinned || !bound {return 0, .Refused}
	if cmd.verb != .Apply {launch = {}}
	active := env^
	auth_env := env.account^
	active.account = &auth_env
	deadline := dispatch.deadline
	if active.effects.deadline != {} && time.tick_diff(active.effects.deadline, deadline) > 0 {deadline = active.effects.deadline}
	auth_env.gate.ctx, auth_env.gate.live, auth_env.gate.active = dispatch.live_ctx, dispatch.live, dispatch.active
	auth_env.gate.deadline = deadline
	active.effects.deadline, active.effects.cancel = deadline, (^transport.Cancel)(dispatch.cancel)
	active.effects.user, active.effects.live = dispatch.live_ctx, dispatch.live
	// Test contexts belong to the separately injected test host. The
	// production dispatch owns the saved worker's callback context.
	active.effects.authorize, active.effects.fault = nil, nil
	_, result := x.execute(&active, cmd, out, allocator, preview, launch)
	#partial switch result.category {
	case .Complete:
		if result.written <= 0 || result.written > len(out) || !dispatch.live(dispatch.live_ctx) {
			return 0, .Lost if cmd.verb == .Apply else .Failed
		}
		if cmd.verb == .Apply && !result.durable {return 0, .Lost}
		return result.written, .Ok
	case .Denied, .Invalid: return 0, .Refused
	case .Unknown, .Pending: return 0, .Lost
	case .Partial: return 0, .Lost if cmd.verb == .Apply else .Failed
	case .Unsent:
		if !dispatch.active(dispatch.live_ctx) {return 0, .Stopped}
	}
	return 0, .Failed
}
