package runhost

import "core:mem"
import "core:strconv"
import "core:time"
import fc "../flowcore"
import wrike "../connectors/wrike"
import reader "../connectors/wrike/reader"
import spec "../connectors/wrike/spec"
import fpl "../flowplan"

native_wrike_preview :: proc(plan: ^fpl.Plan, coord: Catalog_Coord, index: fpl.Step_Index) ->
	(Native_Connector_Preview, fpl.Wrike_View, bool) {
	preview, op, raw, found := native_service_preview(plan, coord, index)
	view, typed := raw.(fpl.Wrike_View)
	if !found || op != .Wrike || !typed {return {}, {}, false}
	return preview, view, true
}

Wrike_Preview_Text :: struct {
	snapshot: [CATALOG_TOKEN_MAX]u8,
	source, instance: [64]u8,
}

native_wrike_context :: proc(p: Native_Connector_Preview, out: ^Wrike_Preview_Text) -> (wrike.Workflow_Preview, bool) {
	if out == nil || p.source == {} || p.instance == {} || !catalog_id_valid(p.step) {return {}, false}
	if !catalog_coord_valid(p.snapshot) {return {}, false}
	authority, digits: [32]u8
	authority_id := p.snapshot.authority
	parts := [?]string{wrike.hex(authority_id[:], authority[:]), "/", p.snapshot.id, "/",
	                  strconv.write_uint(digits[:], u64(p.snapshot.sequence), 10)}
	size := 0
	for part in parts {
		if len(part) > len(out.snapshot) - size {return {}, false}
		size += copy(out.snapshot[size:], part)
	}
	snap := string(out.snapshot[:size])
	source, instance := p.source, p.instance
	return {source = wrike.hex(source[:], out.source[:]), instance = wrike.hex(instance[:], out.instance[:]),
	        snapshot = snap, owner = NATIVE_CATALOG_OWNER, step = p.step}, true
}

native_wrike_approval :: proc(env: ^wrike.Env, view: fpl.Wrike_View, grant: Native_Wrike_Grant,
                              p: Native_Connector_Preview, require_fresh: bool, a: mem.Allocator) -> ([32]u8, bool) {
	if !native_wrike_grant(grant, view) || spec.get(view.operation).role == .Reader {return {}, false}
	select, ok := fpl.wrike_selection(view)
	text: Wrike_Preview_Text
	preview, encoded := native_wrike_context(p, &text)
	if !ok || !encoded {return {}, false}
	mutation, built := wrike.mutation_from(&select, a, preview)
	if !built {return {}, false}
	intent: wrike.Intent_ID
	confirmation: wrike.Digest
	if !wrike.parse_hex(grant.apply, intent[:]) || !wrike.parse_hex(grant.confirm, confirmation[:]) {
		return {}, false
	}
	id, valid := wrike.approval(env, &mutation, intent, confirmation, require_fresh)
	return ([32]u8)(id), valid
}

// Adopted by the stored native worker after the shared grant and policy seal
// have been reopened. It never obtains credentials from workflow operands.
native_wrike_read :: proc(env: ^wrike.Env, view: fpl.Wrike_View, grant: Native_Wrike_Grant, a: mem.Allocator) ->
	([]u8, Native_Result) {
	if !native_wrike_grant(grant, view) || spec.get(view.operation).role != .Reader {return nil, .Refused}
	selection, ok := fpl.wrike_selection(view)
	direct, parsed := wrike.direct_request(&selection)
	if !ok || !parsed {return nil, .Refused}
	document, vars, built := reader.direct(direct, selection.options[.Select], a)
	if !built {return nil, .Refused}
	opts := wrike.Query_Options{document = document, variables = vars, grants = selection.grants,
		sink_grant = grant.create_grant, single = true}
	if !wrike.validate_query(opts) {return nil, .Refused}
	binding, state, st := wrike.inspect(env, view.account, selection.options[.Host], a)
	if st != .Ok || state != .Active {return nil, .Refused}
	out, result := wrike.query(env, &binding, opts, a, fc.MAX_RESULT_BYTES)
	switch result {
	case .Ok: return out, .Ok
	case .Publication_Unknown: return nil, .Lost
	case .Invalid, .Unavailable: return nil, .Failed
	}
	return nil, .Failed
}

native_wrike_apply :: proc(env: ^wrike.Env, view: fpl.Wrike_View, grant: Native_Wrike_Grant,
                           work: ^Native_Dispatch, a: mem.Allocator) -> (wrike.Receipt, Native_Result) {
	if work == nil || work.grant == nil || work.cancel == nil || work.active == nil ||
	   work.live == nil || work.op != .Wrike {return {}, .Refused}
	current, typed := work.view.(fpl.Wrike_View)
	authority, granted := work.grant.service.(Native_Wrike_Grant)
	if !typed || !granted || current != view || authority != grant {return {}, .Refused}
	if !work.active(work.live_ctx) || time.tick_diff(time.tick_now(), work.deadline) <= 0 {return {}, .Stopped}
	if !work.live(work.live_ctx) {return {}, .Refused}
	if !native_wrike_grant(grant, view) || spec.get(view.operation).role == .Reader {return {}, .Refused}
	d := work.connector
	t := d.ticket
	if !native_wrike_dispatch_valid(d) {return {}, .Refused}
	text: Wrike_Preview_Text
	p, encoded := native_wrike_context(d.preview, &text)
	selection, ok := fpl.wrike_selection(view)
	if !encoded || !ok {return {}, .Refused}
	request, parsed := wrike.mutation_from(&selection, a, p)
	id: wrike.Intent_ID
	tag: wrike.Digest
	if !parsed || !wrike.parse_hex(grant.apply, id[:]) || !wrike.parse_hex(grant.confirm, tag[:]) {
		return {}, .Refused
	}
	r := wrike.apply(env, &request, id, tag, {
		preview = p, seal = wrike.Digest(d.policy), device = d.device, inode = d.inode,
		run = t.run_id, step = u32(t.step), serial = u32(t.serial),
	})
	#partial switch r.state {
	case .Completed, .Pending: return r, .Ok
	case .Outcome_Unknown: return r, .Lost
	case .Stopped: return r, .Stopped
	case .Invalid, .Refused, .Expired, .Already_Consumed:
		return r, .Refused if work.active(work.live_ctx) else .Stopped
	}
	return r, .Failed
}

native_wrike_dispatch_valid :: proc(d: Native_Connector_Dispatch) -> bool {
	t := d.ticket
	text: Wrike_Preview_Text
	_, pinned := native_wrike_context(d.preview, &text)
	return pinned && d.policy != {} && d.device != 0 && d.inode != 0 &&
	       t.run_id != 0 && t.serial != 0 && t.wave == 0 && t.item == 0
}

native_wrike_identity :: proc(env: ^wrike.Env, view: fpl.Wrike_View, a: mem.Allocator) -> ([32]u8, bool) {
	selection, ok := fpl.wrike_selection(view)
	if !ok {return {}, false}
	if spec.get(view.operation).role != .Reader {
		m, built := wrike.mutation_from(&selection, a)
		if !built {return {}, false}
		hash, bound := wrike.mutation_identity(env, &m, a)
		return ([32]u8)(hash), bound
	}
	r, valid := wrike.direct_request(&selection)
	if !valid {return {}, false}
	hash, bound := wrike.read_identity(env, view.account, selection.options[.Host], r, selection.options[.Select],
	                                  selection.options[.Sink_Grant], a)
	return ([32]u8)(hash), bound
}
