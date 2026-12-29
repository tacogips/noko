#+build darwin
package runhost

import fpl "../flowplan"

// The catalog ID borrows the session snapshot through the physical join.
@(private)
native_bind_home :: proc(s: ^Session, view: fpl.Home_View, selector: [32]u8) -> (fpl.Home_View, bool) {
	if s == nil || !s.admitted.has || selector == {} || s.cat_snap_n <= 0 || s.cat_snap_n > len(s.cat_snap) ||
	   s.admitted.revision == {} || s.admitted.instance == {} || view.authority != {} ||
	   view.workflow_id != "" || view.sequence != 0 || view.revision != {} || view.instance != {} ||
	   view.grant_digest != {} {
		return {}, false
	}
	coord, ok := catalog_snapshot_decode(s.cat_snap[:s.cat_snap_n])
	if !ok || !catalog_coord_valid(coord) || !admitted_id_is(&s.admitted, coord.id) {return {}, false}
	bound := view
	bound.authority, bound.workflow_id, bound.sequence = coord.authority, coord.id, coord.sequence
	bound.revision, bound.instance, bound.grant_digest = s.admitted.revision, s.admitted.instance, selector
	return bound, true
}
