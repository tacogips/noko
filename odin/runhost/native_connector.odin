package runhost

import fpl "../flowplan"
import fr "../flowrun"

NATIVE_CATALOG_OWNER :: "local"

// The coordinate ID and step borrow the verified snapshot and compiled plan.
Native_Connector_Preview :: struct {
	snapshot: Catalog_Coord,
	source, instance: [32]u8,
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
	return {coord, sum.revision, sum.instance, step.id}, op, view, true
}

@(private)
native_connector_preview_at :: proc(s: ^Session, index: fpl.Step_Index) -> (Native_Connector_Preview, bool) {
	coord, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
	if !ok {return {}, false}
	return native_connector_preview(&s.admitted.handle, coord, index)
}
