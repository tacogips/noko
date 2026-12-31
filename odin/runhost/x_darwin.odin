package runhost

import "core:crypto/hash"
import "core:mem"
import "core:fmt"
import "core:reflect"
import "core:time"
import fp "../flowplan"
import "../connectors/x"
import sa "../connectors/socialauth"
import spec "../connectors/x/spec"
import soc "../connectors/soceffects"
import transport "../connectors/transport"

x_workflow_command :: proc(view: fp.X_View, grant: ^X_Grant, preview: bool, allocator := context.allocator) -> (x.Command, bool) {
	if !x_workflow_rights(view, grant, preview) {return {}, false}
	cmd := x.Command{verb = .Read, id = view.operation, account = view.account, origin = .X, credential = .Bearer,
		reader_account = grant.rights.reader_account, operands = view.operands, primary = grant.primary}
	if view.choices.origin == .Twitter {cmd.origin = .Twitter}
	#partial switch view.choices.credential {
	case .OAuth1: cmd.credential = .OAuth1
	case .Application: cmd.credential = .Application
	}
	if cmd.primary == {} {cmd.primary = spec.operation_right(view.operation)}
	if view.operation == .digest {cmd.origin, cmd.credential = .Invalid, .Invalid}
	r := &grant.rights
	cmd.read_grants, cmd.create_grants = r.read.paths[:r.read.count], r.create.paths[:r.create.count]
	cmd.output_path, cmd.protected_input, cmd.memory_refs = view.output, view.protected_input, view.memory
	has_status := r.reader_grant == spec.secondary_right(.Media_Status).name
	count := int(r.related_count)+int(has_status)
	if count > 0 {
		related, err := make([]x.Related_Right, count, allocator)
		if err != nil {return {}, false}
		for grant, i in r.related[:r.related_count] {related[i] = {spec.resolve_right(grant.operation), grant.account}}
		if has_status {
			related[count-1] = {spec.secondary_right(.Media_Status), r.reader_account}
		}
		cmd.related = related
	}
	if spec.needs_approval(&cmd.operands) {
		if preview {
			cmd.verb = .Plan
		} else {
			approval, parsed := x.workflow_approval(grant.approval.apply, grant.approval.confirm)
			if !parsed {return {}, false}
			cmd.verb, cmd.approval = .Apply, approval
		}
	}
	return cmd, x.preflight_local_semantics(cmd, allocator)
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
	if env == nil || len(out) < 512 || !native_service_dispatch_valid(dispatch) {
		return 0, .Refused
	}
	view, grant, matched := x_dispatch_parts(dispatch)
	if !matched {return 0, .Refused}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, allocator, allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	cmd, allowed := x_workflow_command(view, &grant, false, mem.dynamic_arena_allocator(&scratch))
	if !allowed {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) || transport.cancelled((^transport.Cancel)(dispatch.cancel)) ||
	   time.tick_diff(time.tick_now(), dispatch.deadline) <= 0 {return 0, .Stopped}
	if !dispatch.live(dispatch.live_ctx) {return 0, .Refused}
	preview, launch, sealed := x_saved_commitments(dispatch.connector, view, &grant)
	if !sealed {return 0, .Refused}

	active := env^
	auth_env: sa.Env
	if env.account != nil {
		auth_env = env.account^
		active.account = &auth_env
	}
	deadline := dispatch.deadline
	if active.effects.deadline != {} && time.tick_diff(active.effects.deadline, deadline) > 0 {deadline = active.effects.deadline}
	// lifetime: the dispatch and original host context are borrowed until
	// the foreground connector call, including its callbacks, returns.
	gate := Saved_X_Gate{dispatch, env.effects, launch}
	auth_env.gate.ctx, auth_env.gate.live, auth_env.gate.active = &gate, saved_x_live, saved_x_active
	auth_env.gate.deadline = deadline
	active.effects.deadline, active.effects.cancel = deadline, (^transport.Cancel)(dispatch.cancel)
	active.effects.user, active.effects.live = &gate, saved_x_live
	active.effects.authorize, active.effects.fault = saved_x_authorize, saved_x_fault
	active.effects.wall_seconds = saved_x_wall
	if spec.get(cmd.id).effect == .Stream {
		stream, valid := x.stream_saved_file(&active, cmd, launch, allocator)
		if !valid {return 0, .Lost}
		summary := fmt.bprintf(out, "{{\"count\":%d,\"stop\":\"%v\"}}\n", stream.count, stream.reason)
		if len(summary) == len(out) || !dispatch.live(dispatch.live_ctx) {return 0, .Lost}
		return len(summary), .Ok
	}
	if cmd.verb != .Apply {launch = {}}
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

@(private)
x_extended_view :: proc(v: fp.X_View, g: ^X_Grant) -> bool {
	return v.operation > .publish_article || v.choices != {} || g.primary == spec.secondary_right(.Rules_Validate) ||
	       v.output != "" || len(v.memory) != 0 || v.operands.local.source != nil || v.operands.attachments != nil ||
	       v.operands.projection.fields != nil
}

// Legacy saved launch bytes remain stable for unchanged flat inputs.
x_saved_preview_commitment :: proc(p: Native_Connector_Preview, v: fp.X_View,
                                     g: ^X_Grant) -> (soc.Digest, bool) {
	base, valid := x_preview_commitment(p)
	if !valid || g == nil {return {}, false}
	if !x_extended_view(v, g) {return base, true}
	if p.operands == {} {return {}, false}
	o := v.operands
	mode, admitted := spec.effective(&o)
	if !admitted {return {}, false}
	required := spec.primary_right(&o)
	h: hash.Context
	hash.init(&h, .SHA256)
	x_hash_field(&h, transmute([]u8)string("noko.x.saved-preview.v2"))
	x_hash_field(&h, base[:])
	operands_digest := p.operands
	x_hash_field(&h, operands_digest[:])
	x_hash_field(&h, transmute([]u8)required.name)
	x_hash_field(&h, transmute([]u8)v.output)
	coordinates := [6]u64le{u64le(required.id), u64le(mode), u64le(v.choices.origin),
		u64le(v.choices.credential), u64le(v.choices.has_origin), u64le(v.choices.has_credential)}
	x_hash_field(&h, (cast(^[48]u8)&coordinates)[:])
	out: soc.Digest
	hash.final(&h, out[:])
	return out, out != {}
}

// Derive the paired digests from a catalog-bound preview and its matching
// view and supplied grant. This performs no account, approval or dispatch I/O.
x_saved_commitments :: proc(p: Native_Connector_Dispatch, v: fp.X_View,
                            g: ^X_Grant) -> (soc.Digest, soc.Digest, bool) {
	if p.preview.operands == {} || p.device == 0 || p.ticket.step != p.preview.step_index ||
	   !x_workflow_rights(v, g, false) {return {}, {}, false}
	preview, pinned := x_saved_preview_commitment(p.preview, v, g)
	if !pinned {return {}, {}, false}
	launch, bound := x_saved_launch_commitment(p, preview, v, g)
	if !bound {return {}, {}, false}
	return preview, launch, true
}

@(private)
x_saved_launch_commitment :: proc(p: Native_Connector_Dispatch, preview: soc.Digest, v: fp.X_View,
                                    g: ^X_Grant) -> (soc.Digest, bool) {
	base, valid := x_launch_commitment(p)
	if !valid || preview == {} {return {}, false}
	if !x_extended_view(v, g) {return base, true}
	h: hash.Context
	hash.init(&h, .SHA256)
	x_hash_field(&h, transmute([]u8)string("noko.x.saved-launch.v2"))
	x_hash_field(&h, base[:])
	sealed := preview
	x_hash_field(&h, sealed[:])
	out: soc.Digest
	hash.final(&h, out[:])
	return out, out != {}
}

@(private)
Saved_X_Gate :: struct {
	dispatch: ^Native_Dispatch,
	source: soc.Context,
	launch: soc.Digest,
}

@(private)
saved_x_active :: proc(user: rawptr) -> bool {
	gate := cast(^Saved_X_Gate)user
	d := gate.dispatch
	return d.active(d.live_ctx) && !transport.cancelled((^transport.Cancel)(d.cancel))
}

@(private)
saved_x_live :: proc(user: rawptr) -> bool {
	gate := cast(^Saved_X_Gate)user
	d := gate.dispatch
	return saved_x_active(user) && d.live(d.live_ctx) &&
	       (gate.source.live == nil || gate.source.live(gate.source.user))
}

@(private)
saved_x_authorize :: proc(user: rawptr, request: soc.Authorization) -> bool {
	gate := cast(^Saved_X_Gate)user
	return saved_x_live(user) && (request.launch == {} || request.launch == gate.launch) &&
	       (gate.source.authorize == nil || gate.source.authorize(gate.source.user, request))
}

@(private)
saved_x_fault :: proc(user: rawptr, point: soc.Fault, ordinal: u32) -> bool {
	gate := cast(^Saved_X_Gate)user
	return gate.source.fault == nil || gate.source.fault(gate.source.user, point, ordinal)
}

@(private)
saved_x_wall :: proc(user: rawptr) -> i64 {
	gate := cast(^Saved_X_Gate)user
	return gate.source.wall_seconds(gate.source.user) if gate.source.wall_seconds != nil else 0
}
