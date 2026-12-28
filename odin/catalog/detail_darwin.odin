package catalog

import "core:mem"
import fp "../flowplan"
import host "../planhost"

// Detail owns its ID and optional source independently of the database and plan.
Detail :: struct {
 id: [MAX_ID_BYTES]u8,
 id_len: int,
 authority: [16]u8,
 sequence, commit, parent, restore: i64,
 kind: Intent,
 revision, instance: Digest,
 view: host.View,
 // Set only for the current live head of a user owned workflow. A historical
 // snapshot never carries the present activation state.
 current, active: bool,
 bytes: []u8,
 allocator: mem.Allocator,
}

release_detail :: proc(d: ^Detail) {
 if d == nil { return }
 if d.bytes != nil { delete(d.bytes, d.allocator) }
 d^ = {}
}

detail :: proc(o: ^Owner, caller: Caller, id: string, key: Snapshot, include_source: bool, a: mem.Allocator) -> (Detail, Error) {
 return detail_inputs(o, caller, id, key, include_source, {}, a)
}

// Show and export with resupplied inputs. Exported source bytes are exact and
// independent of the inputs. A delete snapshot carries no content to bind.
detail_inputs :: proc(o: ^Owner, caller: Caller, id: string, key: Snapshot, include_source: bool, inputs: host.Inputs, a: mem.Allocator) -> (result: Detail, err: Error) {
 if !caller.read || (include_source && !caller.source) || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || !valid_id(id) { return {}, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 local, failure := detail_inputs_in_transaction(o, id, key, include_source, inputs, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_detail(&local)
  return {}, .Unknown
 }
 if failure != .None { release_detail(&local); return {}, failure }
 return local, .None
}

@(private)
detail_inputs_in_transaction :: proc(o: ^Owner, id: string, key: Snapshot, include_source: bool, inputs: host.Inputs, a: mem.Allocator) -> (result: Detail, err: Error) {
 // The activation bit is trusted only from a layout proved in this transaction.
 if e := check_layout(o.db, o.root.authority); e != .None { return {}, e }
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
 if snapshot.kind != .Delete {
  defer fp.release(&plan)
  if include_source && snapshot.tag == 2 { return {}, .Unsupported }
  if diagnostic := host.project(&plan, &result.view); diagnostic.code != .None {
   if diagnostic.code == .Out_Of_Memory { return {}, .Out_Of_Memory }
   return {}, .Damaged_Snapshot
  }
  result.view.revision, result.view.instance = snapshot.revision, snapshot.instance
 }
 head, exists, head_error := query_head(o, id)
 if head_error != .None { return {}, head_error }
 if exists && head.live && head.user_owned && head.key == selected {
  result.current = true
  result.active = !head.inactive
 }
 copy(result.id[:], id); result.id_len = len(id)
 result.authority = selected.authority; result.sequence = selected.sequence
 result.commit = snapshot.commit; result.parent = snapshot.parent; result.restore = snapshot.restore
 result.kind = snapshot.kind; result.revision = snapshot.revision; result.instance = snapshot.instance
 result.allocator = a
 if include_source { result.bytes = snapshot.bytes; snapshot.bytes = nil }
 return result, .None
}
