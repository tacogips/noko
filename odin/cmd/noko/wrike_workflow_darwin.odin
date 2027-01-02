package main

import "core:crypto/hash"
import "core:mem"
import "core:os"
import "core:time"
import transport "../../connectors/transport"
import wrike "../../connectors/wrike"
import spec "../../connectors/wrike/spec"
import fc "../../flowcore"
import fp "../../flowplan"
import rh "../../runhost"

WRIKE_WORKFLOW_LIMIT :: 120 * time.Second

@(private)
wrike_snapshot_command :: proc(home: string, selection: ^spec.Selection) -> int {
	if selection.mode != .Plan {return wrike_error("snapshot effects require workflow run with a reviewed plan")}
	for seen, option in selection.seen {
		#partial switch option {
		case .Account, .Grant, .Snapshot, .Step, .Plan, .Reader, .Reader_Grant:
		case: if seen {return wrike_error("snapshot supplies all effect operands")}
		}
	}
	args := Wrike_Snapshot_Args{home, selection}
	return with_service_step(selection.options[.Snapshot], selection.options[.Step], &args, wrike_snapshot_visit)
}

@(private)
Wrike_Snapshot_Args :: struct {home: string, selection: ^spec.Selection}

@(private)
wrike_snapshot_visit :: proc(ctx: rawptr, pinned: rh.Native_Connector_Preview, op: fp.Native_Op, raw: fp.Native_View) -> int {
	args := (^Wrike_Snapshot_Args)(ctx)
	view, typed := raw.(fp.Wrike_View)
	caller := args.selection
	if !typed || op != .Wrike || view.operation != caller.op || view.account != caller.account {
		return wrike_error("snapshot operation or account mismatch", 3)
	}
	if view.options[.Reader] != caller.options[.Reader] || view.options[.Reader_Grant] != caller.options[.Reader_Grant] {
		return wrike_error("snapshot reader grant mismatch", 3)
	}
	text: rh.Wrike_Preview_Text
	preview, encoded := rh.native_wrike_context(pinned, &text)
	stored, selected := fp.wrike_selection(view)
	if !encoded || !selected {return wrike_error("snapshot operands refused", 3)}
	request, built := wrike.mutation_from(&stored, context.temp_allocator, preview)
	if !built {return wrike_error("snapshot operands refused", 3)}

	offline: Wrike_Offline_Peer
	test, ready := wrike_offline_open(&offline)
	if !ready {return wrike_error("offline TLS fixture required", 1)}
	defer wrike_offline_close(&offline)
	host: Wrike_Host
	if !wrike_open_host(&host, args.home, false, &wrike_cancel, test, WRIKE_WORKFLOW_LIMIT) {
		return wrike_error("account store unavailable", 3)
	}
	defer wrike_close_host(&host)
	plan, result := wrike.preview(&host.env, &request)
	if result != .Planned {return wrike_error("snapshot preview refused", 3)}
	if !wrike_close_host(&host) {return wrike_error("snapshot account store could not close", 1)}
	return wrike_print_preview(&plan, &request)
}

@(private)
wrike_workflow_bind :: proc(view: fp.Wrike_View, grant: ^rh.Native_Wrike_Grant,
                            preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	if grant == nil || !rh.native_wrike_grant(grant^, view) {return {}, false}
	text: rh.Wrike_Preview_Text
	if _, pinned := rh.native_wrike_context(preview, &text); !pinned {return {}, false}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	context.temp_allocator = a

	offline: Wrike_Offline_Peer
	test, ready := wrike_offline_open(&offline)
	if !ready {return {}, false}
	defer wrike_offline_close(&offline)
	host: Wrike_Host
	if !wrike_open_host(&host, os.get_env("HOME", a), false, nil, test, WRIKE_WORKFLOW_LIMIT) {return {}, false}
	defer wrike_close_host(&host)
	identity, bound := rh.native_wrike_identity(&host.env, view, a)
	if !bound || identity == {} {return {}, false}
	if spec.get(view.operation).role == .Reader {
		if !wrike_close_host(&host) {return {}, false}
		return identity, true
	}
	approval, approved := rh.native_wrike_approval(&host.env, view, grant^, preview, fresh, a)
	if !approved || approval == {} {return {}, false}
	current, unchanged := rh.native_wrike_identity(&host.env, view, a)
	if !unchanged || current != identity {return {}, false}
	domain := "noko/wrike/workflow/approved/v1"
	digest: hash.Context
	hash.init(&digest, .SHA256)
	hash.update(&digest, transmute([]u8)domain)
	hash.update(&digest, identity[:])
	hash.update(&digest, approval[:])
	result: [32]u8
	hash.final(&digest, result[:])
	if result == {} || !wrike_close_host(&host) {return {}, false}
	return result, true
}

@(private)
Wrike_Worker_Live :: struct {
	host: ^Wrike_Host,
	work: ^rh.Native_Dispatch,
}

@(private)
wrike_worker_live :: proc(ctx: rawptr) -> bool {
	w := (^Wrike_Worker_Live)(ctx)
	return w.work.live(w.work.live_ctx) && wrike_home_live(w.host)
}

@(private)
wrike_worker_locked_live :: proc(ctx: rawptr) -> bool {
	w := (^Wrike_Worker_Live)(ctx)
	return w.work.active(w.work.live_ctx) && wrike_home_live(w.host)
}

@(private)
wrike_workflow_run :: proc(dispatch: ^rh.Native_Dispatch, out: []u8,
                           allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if len(out) != 0 {mem.zero_explicit(raw_data(out), len(out))}
	if dispatch == nil || dispatch.grant == nil || dispatch.cancel == nil || dispatch.active == nil ||
	   dispatch.live == nil || dispatch.op != .Wrike || len(out) == 0 ||
	   !rh.native_wrike_dispatch_valid(dispatch.connector) {return 0, .Refused}
	view, typed := dispatch.view.(fp.Wrike_View)
	grant, granted := dispatch.grant.service.(rh.Native_Wrike_Grant)
	if !typed || !granted || !rh.native_wrike_grant(grant, view) {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) {return 0, .Stopped}
	if !dispatch.live(dispatch.live_ctx) {return 0, .Refused}

	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, block_allocator = allocator, array_allocator = allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	context.temp_allocator = a
	offline: Wrike_Offline_Peer
	test, ready := wrike_offline_open(&offline)
	if !ready {return 0, .Refused}
	defer wrike_offline_close(&offline)
	host: Wrike_Host
	now := time.tick_now()
	lifetime := min(WRIKE_WORKFLOW_LIMIT, time.tick_diff(now, dispatch.deadline))
	if lifetime <= 0 {return 0, .Stopped}
	if !wrike_open_host(&host, os.get_env("HOME", a), false, (^transport.Cancel)(dispatch.cancel), test, lifetime) {
		return 0, .Refused if dispatch.active(dispatch.live_ctx) else .Stopped
	}
	defer wrike_close_host(&host)
	host.env.deadline = time.tick_add(now, lifetime)
	live := Wrike_Worker_Live{&host, dispatch}
	host.env.live_ctx, host.env.live, host.env.locked_live = &live, wrike_worker_live, wrike_worker_locked_live
	limit := min(len(out), fc.MAX_RESULT_BYTES)
	if spec.get(view.operation).role == .Reader {
		data, result := rh.native_wrike_read(&host.env, view, grant, a)
		defer if len(data) > 0 {mem.zero_explicit(raw_data(data), len(data))}
		if result != .Ok {
			if result != .Lost && !dispatch.active(dispatch.live_ctx) {return 0, .Stopped}
			return 0, result
		}
		if len(data) == 0 || len(data) > limit || !wrike.active(&host.env) || !wrike_close_host(&host) {
			return 0, .Lost if view.operation == .Attachments_Download else .Failed
		}
		return copy(out, data), .Ok
	}
	receipt, result := rh.native_wrike_apply(&host.env, view, grant, dispatch, a)
	if result != .Ok {return 0, result}
	data := wrike_receipt_text(&receipt)
	if len(data) == 0 || len(data) > limit || !wrike.active(&host.env) || !wrike_close_host(&host) {
		return 0, .Lost
	}
	return copy(out, data), .Ok
}
