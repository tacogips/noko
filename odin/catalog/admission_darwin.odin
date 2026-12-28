package catalog

import "core:mem"
import fp "../flowplan"
import host "../planhost"

// Read authority is checked before consulting the catalog or snapshot bytes.
inspect :: proc(o: ^Owner, caller: Caller, id: string, key: Snapshot, a: mem.Allocator) -> (host.View, Error) {
 return inspect_inputs(o, caller, id, key, {}, a)
}

// Inputs are resupplied on every content read and never stored. A stale or
// wrong binding, or an unapproved permission, fails before any projection.
inspect_inputs :: proc(o: ^Owner, caller: Caller, id: string, key: Snapshot, inputs: host.Inputs, a: mem.Allocator) -> (result: host.View, err: Error) {
 if !caller.read || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || !valid_id(id) { return {}, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 defer if sql_rollback(o.db) != .None { o.quarantined = true; result = {}; err = .Unknown }
 selected := key
 if selected == (Snapshot{}) {
  head, exists, e := query_head(o, id)
  if e != .None { return {}, e }
  if !exists || !head.live { return {}, .Missing }
  selected = head.key
 }
 if selected.id != id { return {}, .Invalid_Input }
 plan: fp.Plan
 snapshot, e := load_snapshot(o, selected, a, &plan, inputs)
 if e != .None { return {}, e }
 defer release_snapshot(&snapshot)
 if snapshot.kind == .Delete { return {}, .Missing }
 defer fp.release(&plan)
 view: host.View
 if host.project(&plan, &view).code != .None { return {}, .Damaged_Snapshot }
 view.revision, view.instance = snapshot.revision, snapshot.instance
 return view, .None
}
