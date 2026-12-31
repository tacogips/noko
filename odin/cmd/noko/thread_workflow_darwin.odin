package main

import "core:crypto/hash"
import "core:mem"
import threads "../../connectors/thread"
import effects "../../connectors/soceffects"
import spec "../../connectors/thread/spec"
import fp "../../flowplan"
import rh "../../runhost"

@(private)
thread_snapshot_preview :: proc(call: ^spec.Invocation) -> int {
	return with_service_step(call.snapshot, call.step, call, thread_snapshot_visit)
}

@(private)
thread_snapshot_visit :: proc(ctx: rawptr, pinned: rh.Native_Connector_Preview, op: fp.Native_Op,
                              native: fp.Native_View) -> int {
	call := (^spec.Invocation)(ctx)
	view, typed := native.(fp.Thread_View)
	if !typed || op != .Thread || view.operation != call.id || view.account != call.account {return 3}
	rights := rh.Social_Rights{reader_account = call.reader_account, reader_grant = call.reader_grant}
	if call.related != "" {
		operation, account, valid := spec.split_once(call.related, "@")
		if !valid {return 2}
		rights.related[0], rights.related_count = {operation, account}, 1
	}
	grant := rh.Thread_Grant{operation = view.operation, account = view.account, rights = rights}
	return thread_workflow_preview(view, &grant, pinned)
}

@(private)
thread_workflow_call :: proc(view: fp.Thread_View, grant: ^rh.Thread_Grant, preview: bool) -> (spec.Invocation, bool) {
	if !rh.thread_workflow_rights(view, grant, preview) {return {}, false}
	mode := spec.Invocation_Mode.Read
	if spec.row(view.operation).mode == .Effect {mode = .Preview if preview else .Apply}
	call := spec.Invocation{id = view.operation, mode = mode, account = view.account, operands = view.operands,
		reader_account = grant.rights.reader_account, reader_grant = grant.rights.reader_grant,
		apply = grant.approval.apply, confirm = grant.approval.confirm, assertion = grant.approval.assertions.id}
	if grant.rights.related_count != 0 {
		// Rights checking proves this exact selector; construction needs no
		// argument or credential allocation from a worker.
		related := grant.rights.related[0]
		if related.operation != "publish" || related.account != view.account {return {}, false}
	}
	return call, true
}

@(private)
thread_workflow_related :: proc(call: ^spec.Invocation, storage: []u8) {
	if spec.extra_publish(call.id, call.operands) {
		n := copy(storage, "publish@")
		n += copy(storage[n:], call.account)
		call.related = string(storage[:n])
	}
}

@(private)
thread_preview_coordinate :: proc(p: rh.Native_Connector_Preview) -> (effects.Digest, bool) {
	p := p
	if !rh.catalog_coord_valid(p.snapshot) || !rh.catalog_id_valid(p.step) || p.source == {} || p.instance == {} {
		return {}, false
	}
	h: hash.Context
	hash.init(&h, .SHA256)
	thread_workflow_text(&h, "noko.thread.saved-preview.v1")
	thread_workflow_text(&h, rh.NATIVE_CATALOG_OWNER)
	thread_workflow_text(&h, string(p.snapshot.authority[:]))
	thread_workflow_text(&h, p.snapshot.id)
	thread_workflow_number(&h, u64(p.snapshot.sequence))
	thread_workflow_text(&h, string(p.source[:]))
	thread_workflow_text(&h, string(p.instance[:]))
	thread_workflow_text(&h, p.step)
	digest: effects.Digest
	hash.final(&h, digest[:])
	return digest, digest != {}
}

@(private)
thread_workflow_text :: proc(h: ^hash.Context, field: string) {
	thread_workflow_number(h, u64(len(field)))
	hash.update(h, transmute([]u8)field)
}

@(private)
thread_workflow_number :: proc(h: ^hash.Context, number: u64) {
	n := u64le(number)
	hash.update(h, (cast(^[8]u8)&n)[:])
}

@(private)
thread_workflow_preview :: proc(view: fp.Thread_View, grant: ^rh.Thread_Grant, pinned: rh.Native_Connector_Preview) -> int {
	coordinate, bound := thread_preview_coordinate(pinned)
	call, valid := thread_workflow_call(view, grant, true)
	if !bound || !valid {return 3}
	related: [72]u8
	thread_workflow_related(&call, related[:])
	state: Thread_Host
	if spec.row(view.operation).mode != .Intent &&
		!thread_open(&state, false, call.mode == .Preview, call.mode == .Preview, nil, context.allocator) {
		_ = thread_close(&state)
		return 3
	}
	// Preview for a saved read seals metadata only. It never fetches the
	// provider response or consumes the effect approval.
	if call.mode != .Preview {
		_, permitted := threads.bind_read(&state.host, call, coordinate, context.allocator)
		if spec.row(view.operation).mode != .Intent && !thread_close(&state) {return 1}
		if !permitted {return 3}
		return help_write("Threads saved step is ready for explicit launch authorization\n")
	}
	out: [4096]u8
	n, outcome := threads.invoke(&state.host, call, coordinate, {}, out[:], context.allocator)
	if !thread_close(&state) {return 1}
	if outcome.category != .Complete {return 3}
	return help_write(string(out[:n]))
}

@(private)
thread_workflow_bind :: proc(view: fp.Thread_View, grant: ^rh.Thread_Grant, pinned: rh.Native_Connector_Preview,
                             fresh: bool) -> ([32]u8, bool) {
	coordinate, bound := thread_preview_coordinate(pinned)
	call, valid := thread_workflow_call(view, grant, false)
	if !bound || !valid {return {}, false}
	related: [72]u8
	thread_workflow_related(&call, related[:])
	if spec.row(view.operation).mode == .Intent {
		return threads.bind_read(nil, call, coordinate, context.allocator)
	}
	state: Thread_Host
	if !thread_open(&state, false, call.mode == .Apply, false, nil, context.allocator) {
		_ = thread_close(&state)
		return {}, false
	}
	state.local_only = true
	binding: effects.Digest
	ok: bool
	if call.mode == .Apply {
		binding, ok = threads.bind_approval(&state.host, call, coordinate, {}, fresh, context.allocator)
	} else {
		binding, ok = threads.bind_read(&state.host, call, coordinate, context.allocator)
	}
	closed := thread_close(&state)
	return binding, ok && closed && binding != {}
}

@(private)
thread_workflow_launch :: proc(dispatch: ^rh.Native_Dispatch, coordinate: effects.Digest) -> effects.Digest {
	coordinate := coordinate
	p := &dispatch.connector
	h: hash.Context
	hash.init(&h, .SHA256)
	thread_workflow_text(&h, "noko.thread.saved-launch.v1")
	thread_workflow_text(&h, string(coordinate[:]))
	thread_workflow_text(&h, string(p.policy[:]))
	thread_workflow_number(&h, p.device)
	thread_workflow_number(&h, p.inode)
	thread_workflow_number(&h, u64(p.ticket.run_id))
	thread_workflow_number(&h, u64(p.ticket.serial))
	thread_workflow_number(&h, u64(p.ticket.step))
	thread_workflow_number(&h, u64(p.ticket.wave))
	thread_workflow_number(&h, u64(p.ticket.item))
	result: effects.Digest
	hash.final(&h, result[:])
	return result
}

@(private)
thread_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if !rh.native_service_dispatch_valid(dispatch) || dispatch.op != .Thread {return 0, .Refused}
	view, typed := dispatch.view.(fp.Thread_View)
	grant, granted := dispatch.grant.service.(rh.Thread_Grant)
	if !typed || !granted {return 0, .Refused}
	call, valid := thread_workflow_call(view, &grant, false)
	pinned, bound := thread_preview_coordinate(dispatch.connector.preview)
	if !valid || !bound {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) || !dispatch.live(dispatch.live_ctx) {return 0, .Stopped}
	related: [72]u8
	thread_workflow_related(&call, related[:])
	if spec.row(view.operation).mode == .Intent {
		n, rendered := threads.intent_link(call.id, call.operands, out)
		if !dispatch.live(dispatch.live_ctx) {return 0, .Stopped}
		return n, .Ok if rendered else .Failed
	}
	state: Thread_Host
	if !thread_open(&state, false, call.mode == .Apply, false, dispatch, allocator) {
		_ = thread_close(&state)
		return 0, .Refused
	}
	launch := thread_workflow_launch(dispatch, pinned)
	n, outcome := threads.invoke(&state.host, call, pinned, launch, out, allocator)
	live := thread_live(&state)
	closed := thread_close(&state)
	if !closed || n < 0 || n > len(out) || (!live && outcome.durable) {return 0, .Lost}
	switch outcome.category {
	case .Complete:
		if !live {return 0, .Stopped}
		if call.mode == .Apply && !outcome.durable {return 0, .Lost}
		return n, .Ok
	case .Denied, .Invalid: return 0, .Refused
	case .Unsent: return 0, .Stopped
	case .Rejected: return 0, .Failed
	case .Unknown, .Pending, .Partial: return 0, .Lost
	}
	return 0, .Lost
}
