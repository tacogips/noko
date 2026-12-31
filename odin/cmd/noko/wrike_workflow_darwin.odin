package main

import "core:mem"
import "core:os"
import "core:time"
import catalog "../../catalog"
import transport "../../connectors/transport"
import wrike "../../connectors/wrike"
import spec "../../connectors/wrike/spec"
import fp "../../flowplan"
import ph "../../planhost"
import rh "../../runhost"

@(private)
wrike_snapshot_command :: proc(home: string, selection: ^spec.Selection, test: ^transport.Test_Setup) -> int {
	if selection.mode != .Plan {return wrike_error("snapshot effects require workflow run with a reviewed plan")}
	for seen, option in selection.seen {
		#partial switch option {
		case .Account, .Grant, .Snapshot, .Step, .Plan:
		case: if seen {return wrike_error("snapshot supplies all effect operands")}
		}
	}
	coord, valid := rh.catalog_token_parse(selection.options[.Snapshot])
	if !valid || !rh.catalog_id_valid(selection.options[.Step]) {return wrike_error("invalid snapshot or step")}
	root, bound := catalog_read_root()
	if !bound {return wrike_error("catalog root unavailable", 1)}
	state := Catalog_Run_State{
		root = root, expected = catalog.Snapshot{authority = coord.authority, id = coord.id, sequence = coord.sequence},
	}
	root_open := true
	defer if root_open && !state.retained {_ = catalog_close_root_checked(root)}
	selected: rh.Catalog_Selected
	if catalog_run_begin(&state, &selected) != .Ok {
		if state.retained {_ = catalog_run_close_owner(&state)}
		return wrike_error("snapshot unavailable", 3)
	}
	plan, diagnostic := ph.open_inputs(selected.source, {}, ph.stored_native_caps(), context.allocator)
	defer fp.release(&plan)
	released := catalog_run_release(&state)
	if state.retained {_ = catalog_run_close_owner(&state)}
	if !released || state.retained {return wrike_error("snapshot could not close", 1)}
	root_open = false
	if !catalog_close_root_checked(root) {return wrike_error("catalog root could not close", 1)}
	if diagnostic.code != .None {return wrike_error("snapshot workflow refused", 3)}
	sum, known := fp.summary(&plan)
	if !known || sum.revision != selected.revision || sum.instance != selected.instance {return wrike_error("snapshot changed", 3)}
	for index in 0..<sum.steps {
		step, found := fp.step(&plan, fp.Step_Index(index))
		if !found || step.id != selection.options[.Step] {continue}
		pinned, view, admitted := rh.native_wrike_preview(&plan, coord, fp.Step_Index(index))
		if !admitted || view.operation != selection.op || view.account != selection.account {
			return wrike_error("snapshot operation or account mismatch", 3)
		}
		text: rh.Wrike_Preview_Text
		preview, encoded := rh.native_wrike_context(pinned, &text)
		stored, typed := fp.wrike_selection(view)
		if !encoded || !typed {return wrike_error("snapshot operands refused", 3)}
		request, built := wrike.mutation_from(&stored, context.temp_allocator, preview)
		if !built {return wrike_error("snapshot operands refused", 3)}
		host: Wrike_Host
		if !wrike_open_host(&host, home, false, &wrike_cancel, test, 120 * time.Second) {
			return wrike_error("account store unavailable", 3)
		}
		defer wrike_close_host(&host)
		plan, result := wrike.preview(&host.env, &request)
		if result != .Planned {return wrike_error("snapshot preview refused", 3)}
		return wrike_print_preview(&plan, &request)
	}
	return wrike_error("snapshot step unavailable", 3)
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
wrike_workflow_approval :: proc(view: fp.Wrike_View, grant: rh.Native_Wrike_Grant,
                                preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	context.temp_allocator = a
	host: Wrike_Host
	if !wrike_open_host(&host, os.get_env("HOME", a), false, nil, nil, 120 * time.Second) {return {}, false}
	defer wrike_close_host(&host)
	return rh.native_wrike_approval(&host.env, view, grant, preview, fresh, a)
}

@(private)
wrike_workflow_worker :: proc(view: fp.Wrike_View, grant: rh.Native_Wrike_Grant, job: ^rh.Native_Dispatch,
                              output: []u8, allocator: mem.Allocator) -> (int, rh.Native_Result) {
	if job == nil || job.live == nil || job.cancel == nil || !job.live(job.live_ctx) || len(output) == 0 {
		return 0, .Stopped
	}
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch, block_allocator = allocator, array_allocator = allocator)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	context.temp_allocator = a
	home := os.get_env("HOME", a)
	host: Wrike_Host
	offline: Wrike_Offline_Peer
	test, fixture_ready := wrike_offline_open(&offline)
	if !fixture_ready {return 0, .Refused}
	defer wrike_offline_close(&offline)
	if !wrike_open_host(&host, home, false, (^transport.Cancel)(job.cancel), test,
	                    min(120 * time.Second, time.tick_diff(time.tick_now(), job.deadline))) {
		return 0, .Refused
	}
	defer wrike_close_host(&host)
	live := Wrike_Worker_Live{&host, job}
	host.env.live_ctx, host.env.live = &live, wrike_worker_live
	if spec.get(view.operation).role == .Reader {
		out, result := rh.native_wrike_read(&host.env, view, grant, a)
		if result != .Ok {return 0, result}
		if len(out) == 0 || len(out) > len(output) || !wrike.active(&host.env) {return 0, .Failed}
		return copy(output, out), .Ok
	}
	receipt, result := rh.native_wrike_apply(&host.env, view, grant, job, a)
	if result != .Ok {return 0, result}
	out := wrike_receipt_text(&receipt)
	if len(out) == 0 || len(out) > len(output) || !wrike.active(&host.env) {return 0, .Lost}
	return copy(output, out), .Ok
}

@(private)
wrike_workflow_identity :: proc(view: fp.Wrike_View) -> ([32]u8, bool) {
	scratch: mem.Dynamic_Arena
	mem.dynamic_arena_init(&scratch)
	defer mem.dynamic_arena_destroy(&scratch)
	a := mem.dynamic_arena_allocator(&scratch)
	context.temp_allocator = a
	host: Wrike_Host
	if !wrike_open_host(&host, os.get_env("HOME", a), false, nil, nil, 120 * time.Second) {return {}, false}
	defer wrike_close_host(&host)
	return rh.native_wrike_identity(&host.env, view, a)
}
