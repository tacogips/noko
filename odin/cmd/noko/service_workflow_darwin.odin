#+build darwin
package main

import "core:mem"
import "../../catalog"
import fp "../../flowplan"
import ph "../../planhost"
import rh "../../runhost"

// Call the visitor only with a compiled copy from the selected current head.
// The catalog selection and root close checks precede all family inspection.
@(private)
with_service_step :: proc(snapshot, step: string, ctx: rawptr,
                          visit: proc(rawptr, rh.Native_Connector_Preview, fp.Native_Op, fp.Native_View) -> int) -> int {
	coord, valid := rh.catalog_token_parse(snapshot)
	if !valid || !rh.catalog_id_valid(step) || visit == nil {return 2}
	root, bound := catalog_read_root()
	if !bound {return service_error("noko: catalog root unavailable\n", 1)}
	return with_service_step_at_root(root, coord, step, ctx, visit)
}

// Owns the opened root and passes only checked, plan-backed values to visit.
@(private)
with_service_step_at_root :: proc(root: catalog.Verified_Root, coord: rh.Catalog_Coord, step: string, ctx: rawptr,
                                  visit: proc(rawptr, rh.Native_Connector_Preview, fp.Native_Op, fp.Native_View) -> int) -> int {
	if !rh.catalog_coord_valid(coord) || !rh.catalog_id_valid(step) || visit == nil {
		return 2 if catalog_close_root_checked(root) else 1
	}
	state := Catalog_Run_State{
		root = root, expected = catalog.Snapshot{authority = coord.authority, id = coord.id, sequence = coord.sequence},
	}
	selected: rh.Catalog_Selected
	if catalog_run_begin(&state, &selected) != .Ok {
		if state.retained {_ = catalog_run_close_owner(&state)}
		if state.retained || !catalog_close_root_checked(root) || state.cleanup_failed {return 1}
		return 3
	}
	same_coord := selected.coord == coord
	plan, diagnostic := ph.open_inputs(selected.source, {}, ph.stored_native_caps(), context.allocator)
	defer fp.release(&plan)
	released := catalog_run_release(&state)
	if state.retained {_ = catalog_run_close_owner(&state)}
	if state.retained {return 1}
	closed := catalog_close_root_checked(root)
	if !released || !closed || state.cleanup_failed {return 1}
	if !same_coord || diagnostic.code != .None {return 3}
	sum, known := fp.summary(&plan)
	if !known || sum.revision != selected.revision || sum.instance != selected.instance {return 3}
	for i in 0..<sum.steps {
		index := fp.Step_Index(i)
		row, found := fp.step(&plan, index)
		if !found || row.id != step {continue}
		preview, op, view, admitted := rh.native_service_preview(&plan, coord, index)
		if admitted {return visit(ctx, preview, op, view)}
		break
	}
	return service_error("noko: connector: snapshot step refused\n", 3)
}

@(private)
service_workflow_adapter :: proc() -> rh.Native_Service_Adapter {
	return {bind = service_workflow_bind, run = service_workflow_run}
}

@(private)
service_workflow_bind :: proc(ctx: rawptr, op: fp.Native_Op, view: fp.Native_View, grant: ^rh.Service_Grant,
                              preview: rh.Native_Connector_Preview, fresh: bool) -> ([32]u8, bool) {
	if !rh.native_service_grant_matches(grant, op, view) {return {}, false}
	if fp.native_social_operation(op) {
		hooks := social_workflow_hooks()
		return rh.native_social_hooks_bind(&hooks, op, view, grant, preview, fresh)
	}
	#partial switch scoped in view {
	case fp.Wrike_View:
		return wrike_workflow_bind(scoped, &grant^.(rh.Native_Wrike_Grant), preview, fresh)
	case fp.Resend_View:
		return resend_workflow_bind(scoped, &grant^.(rh.Resend_Grant), preview, fresh)
	case fp.DocumentOCR_View:
		return ocr_workflow_bind(scoped, &grant^.(rh.DocumentOCR_Grant), preview, fresh)
	case fp.Docs_View:
		return docs_workflow_bind(scoped, &grant^.(rh.Docs_Grant), preview, fresh)
	case fp.Sheets_View:
		return sheets_workflow_bind(scoped, &grant^.(rh.Sheets_Grant), preview, fresh)
	case fp.Drive_View:
		return drive_workflow_bind(scoped, &grant^.(rh.Drive_Grant), preview, fresh)
	case fp.Calendar_View:
		return calendar_workflow_bind(scoped, &grant^.(rh.Calendar_Grant), preview, fresh)
	case fp.Gmail_Action_View:
		return gmail_action_workflow_bind(scoped, &grant^.(rh.Gmail_Action_Grant), preview, fresh)
	case fp.Public_Search_View, fp.Public_Page_View, fp.Home_View, fp.Google_Service_View, fp.Gmail_View:
		return {}, false
	}
	return {}, false
}

@(private)
service_workflow_run :: proc(ctx: rawptr, dispatch: ^rh.Native_Dispatch, out: []u8, a: mem.Allocator) -> (int, rh.Native_Result) {
	if len(out) == 0 || !rh.native_service_dispatch_valid(dispatch) {return 0, .Refused}
	if !dispatch.active(dispatch.live_ctx) {return 0, .Stopped}
	if fp.native_social_operation(dispatch.op) {
		hooks := social_workflow_hooks()
		return rh.native_social_hooks_run(&hooks, dispatch, out, a)
	}
	#partial switch dispatch.op {
	case .Wrike: return wrike_workflow_run(dispatch, out, a)
	case .Resend: return resend_workflow_run(dispatch, out, a)
	case .DocumentOCR: return ocr_workflow_run(dispatch, out, a)
	case .Docs: return docs_workflow_run(dispatch, out, a)
	case .Sheets: return sheets_workflow_run(dispatch, out, a)
	case .Drive: return drive_workflow_run(dispatch, out, a)
	case .Calendar: return calendar_workflow_run(dispatch, out, a)
	case .Gmail_Action: return gmail_action_workflow_run(dispatch, out, a)
	}
	return 0, .Refused
}
