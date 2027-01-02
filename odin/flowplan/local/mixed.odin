package local

import fp ".."
import fc "../../flowcore"

@(private)
project_mixed :: proc(source: ^fp.Plan, route: fp.Edge_View, d: fp.Items_Source, n: u32, row: ^fc.Step) -> bool {
	if u32(d.mixed_worker) >= n || route.destination == d.mixed_worker ||
	   route.join == d.mixed_worker || d.mixed_worker == route.source {return false}
	for index in ([2]fp.Step_Index{route.destination,d.mixed_worker}) {
		worker, ok := fp.step(source,index)
		if !ok || worker.role != .Worker || worker.owner != route.source || worker.route != .Finish {return false}
	}
	row.mixed = {present = true, worker = u32(d.mixed_worker), callee_digest = d.callee_digest}
	return true
}
