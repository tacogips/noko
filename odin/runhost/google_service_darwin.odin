package runhost

import "core:mem"
import "core:time"
import fpl "../flowplan"

// The host borrows these callbacks until it has joined the native worker.
// The concrete connector supplies identity, dispatch and cancel. The signal
// path may call cancel while dispatch is active.
Google_Service_Boundary :: struct {
	version: u32,
	ctx: rawptr,
	accepts: proc(rawptr, fpl.Native_Op, fpl.Native_View) -> bool,
	identity: proc(rawptr, fpl.Native_Op, fpl.Native_View) -> ([32]u8, bool),
	dispatch: proc(rawptr, ^Native_Dispatch, []u8, mem.Allocator) -> (int, Native_Result),
	cancel: proc(rawptr, ^Native_Cancel),
}

google_service_adapter :: proc(boundary: ^Google_Service_Boundary) -> (Native_Adapter, bool) {
	if boundary == nil || boundary.version == 0 || boundary.accepts == nil || boundary.identity == nil ||
	   boundary.dispatch == nil || boundary.cancel == nil {return {}, false}
	return {
		version = boundary.version,
		ctx = boundary,
		identity = proc(ctx: rawptr, op: fpl.Native_Op, view: fpl.Native_View) -> ([32]u8, bool) {
			if !google_service_view(op, view) {return {}, false}
			owner := (^Google_Service_Boundary)(ctx)
			if !owner.accepts(owner.ctx, op, view) {return {}, false}
			return owner.identity(owner.ctx, op, view)
		},
		run = google_service_work,
		cancel = proc(ctx: rawptr, cancel: ^Native_Cancel) {
			owner := (^Google_Service_Boundary)(ctx)
			owner.cancel(owner.ctx, cancel)
		},
	}, true
}

@(private = "file")
google_service_view :: proc(op: fpl.Native_Op, view: fpl.Native_View) -> bool {
	// The upstream Native_View currently has only these two public arms.
	// Neither belongs to this adapter.
	if _, public_search := view.(fpl.Public_Search_View); public_search {return false}
	if _, public_page := view.(fpl.Public_Page_View); public_page {return false}
	return op != .Invalid && view != nil
}

@(private = "file")
google_service_work :: proc(ctx: rawptr, work: ^Native_Dispatch, output: []u8, allocator: mem.Allocator) -> (int, Native_Result) {
	if work == nil || !google_service_view(work.op, work.view) || work.cancel == nil ||
	   work.grant == nil || work.live == nil || len(output) == 0 {return 0, .Refused}
	if !work.live(work.live_ctx) || time.tick_diff(time.tick_now(), work.deadline) <= 0 {
		return 0, .Stopped
	}
	owner := (^Google_Service_Boundary)(ctx)
	if !owner.accepts(owner.ctx, work.op, work.view) {return 0, .Refused}
	size, status := owner.dispatch(owner.ctx, work, output, allocator)
	live := work.live(work.live_ctx) && time.tick_diff(time.tick_now(), work.deadline) > 0
	if live && status == .Ok && size > 0 && size <= len(output) {return size, .Ok}
	mem.zero_explicit(raw_data(output), len(output))
	if !live {return 0, .Stopped}
	return 0, .Failed if status == .Ok else status
}
