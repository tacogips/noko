package runhost

import fpl "../flowplan"
import fr "../flowrun"

NATIVE_CATALOG_OWNER :: "local"

// The coordinate ID and step borrow the verified snapshot and compiled plan.
Native_Connector_Preview :: struct {
	snapshot: Catalog_Coord,
	source, instance: [32]u8,
	operands: [32]u8, // exact saved social operand bytes
	step_index: u32, // saved social step index
	step: string,
}

Native_Connector_Dispatch :: struct {
	preview: Native_Connector_Preview,
	policy: [32]u8,
	device, inode: u64,
	ticket: fr.Ticket,
}

// Google Service and Gmail preview use the same catalog coordinates and
// keep disjoint operation checks. Callers cannot supply the preview fields.
native_connector_preview :: proc(plan: ^fpl.Plan, coord: Catalog_Coord, index: fpl.Step_Index) -> (Native_Connector_Preview, bool) {
	preview, op, view, ok := native_preview(plan, coord, index)
	if _, google := view.(fpl.Google_Service_View); !ok || op != .Google_Service || !google {return {}, false}
	return preview, true
}

native_gmail_preview :: proc(plan: ^fpl.Plan, coord: Catalog_Coord, index: fpl.Step_Index) -> (Native_Connector_Preview, fpl.Gmail_View, bool) {
	preview, op, view, ok := native_preview(plan, coord, index)
	mail, typed := view.(fpl.Gmail_View)
	if !ok || !typed || !fpl.gmail_view_valid(op, mail) {return {}, {}, false}
	return preview, mail, true
}

@(private)
native_preview :: proc(plan: ^fpl.Plan, coord: Catalog_Coord, index: fpl.Step_Index) -> (Native_Connector_Preview, fpl.Native_Op, fpl.Native_View, bool) {
	sum, valid := fpl.summary(plan)
	step, found := fpl.step(plan, index)
	if !valid || !found || sum.id != coord.id || sum.natives != 1 ||
	   !catalog_coord_valid(coord) || step.role != .Ordinary || step.route == .Fanout {return {}, .Invalid, nil, false}
	op, view, typed := fpl.native(plan, step.node)
	if !typed {return {}, .Invalid, nil, false}
	pinned := Native_Connector_Preview{snapshot = coord, source = sum.revision, instance = sum.instance, step = step.id}
	if fpl.native_social_operation(op) {
		digest, ok := fpl.native_social_operands_digest(plan, step.node)
		if !ok || digest == {} {return {}, .Invalid, nil, false}
		pinned.operands, pinned.step_index = digest, u32(index)
	}
	return pinned, op, view, true
}

@(private)
native_connector_preview_at :: proc(s: ^Session, index: fpl.Step_Index) -> (Native_Connector_Preview, bool) {
	coord, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
	if !ok {return {}, false}
	return native_connector_preview(&s.admitted.handle, coord, index)
}

// The snapshot and ordinary step must already be checked by the catalog host.
// The typed view borrows plan storage throughout a synchronous preview.
native_service_preview :: proc(plan: ^fpl.Plan, coord: Catalog_Coord, index: fpl.Step_Index) ->
	(Native_Connector_Preview, fpl.Native_Op, fpl.Native_View, bool) {
	preview, op, view, ok := native_preview(plan, coord, index)
	if !ok || !native_service_view(op, view) {return {}, .Invalid, nil, false}
	return preview, op, view, true
}

@(private)
native_service_view :: proc(op: fpl.Native_Op, view: fpl.Native_View) -> bool {
	if fpl.native_social_operation(op) {return fpl.native_social_matches(op, view)}
	#partial switch scoped in view {
	case fpl.Wrike_View: return op == .Wrike
	case fpl.Resend_View: return op == .Resend
	case fpl.DocumentOCR_View: return op == .DocumentOCR
	case fpl.Docs_View: return op == .Docs && fpl.docs_view_valid(scoped)
	case fpl.Sheets_View: return op == .Sheets && fpl.sheets_view_valid(scoped)
	case fpl.Drive_View: return op == .Drive && fpl.drive_view_valid(scoped)
	case fpl.Calendar_View: return op == .Calendar && fpl.calendar_view_valid(scoped)
	case fpl.Gmail_Action_View: return op == .Gmail_Action && fpl.gmail_action_view_valid(scoped)
	case fpl.Public_Search_View, fpl.Public_Page_View, fpl.Home_View, fpl.Google_Service_View, fpl.Gmail_View:
		return false
	}
	return false
}

@(private)
native_service_plan :: proc(plan: ^fpl.Plan) -> bool {
	sum, ok := fpl.summary(plan)
	if !ok || sum.natives != 1 {return false}
	for i in 0..<sum.nodes {
		op, view, valid := fpl.native(plan, fpl.Node_Index(i))
		if valid && native_service_view(op, view) {return true}
	}
	return false
}

@(private)
native_social_plan :: proc(plan: ^fpl.Plan) -> bool {
	sum, ok := fpl.summary(plan)
	if !ok || sum.natives != 1 {return false}
	for i in 0..<sum.nodes {
		op, view, valid := fpl.native(plan, fpl.Node_Index(i))
		if valid && fpl.native_social_matches(op, view) {return true}
	}
	return false
}
