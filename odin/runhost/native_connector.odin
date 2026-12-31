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

// Both preview and execution use the compiled source and effective instance,
// never values copied from a caller's connector flags.
native_connector_preview :: proc(plan: ^fpl.Plan, coord: Catalog_Coord, index: fpl.Step_Index) -> (Native_Connector_Preview, bool) {
	sum, valid := fpl.summary(plan)
	step, found := fpl.step(plan, index)
	if !valid || !found || sum.id != coord.id || sum.natives != 1 ||
	   !catalog_coord_valid(coord) || step.role != .Ordinary || step.route == .Fanout {return {}, false}
	op, view, typed := fpl.native(plan, step.node)
	if !typed || op != .Google_Service {return {}, false}
	if _, connector := view.(fpl.Google_Service_View); !connector {return {}, false}
	return {coord, sum.revision, sum.instance, step.id}, true
}

@(private)
native_connector_preview_at :: proc(s: ^Session, index: fpl.Step_Index) -> (Native_Connector_Preview, bool) {
	coord, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
	if !ok {return {}, false}
	return native_connector_preview(&s.admitted.handle, coord, index)
}
