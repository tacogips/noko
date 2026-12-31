#+build darwin
package catalog

import "core:mem"
import fp "../flowplan"
import host "../planhost"

// Reads exact verified revision bytes and all canonical assets for a user copy.
// The returned owner is independent of the catalog and must be released.
registration_source :: proc(o: ^Owner, caller: Caller, key: Snapshot, a: mem.Allocator) -> (Change_Source, Digest_Pair, Error) {
 if !caller.read || !caller.source || !valid_principal(caller.principal) { return {}, {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || key.authority != o.root.authority ||
    !valid_id(key.id) || key.sequence <= 0 { return {}, {}, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, {}, e }
 e := check_layout(o.db, o.root.authority)
 snapshot: Loaded_Snapshot
 if e == .None { snapshot, e = read_snapshot(o, key, a) }
 defer release_snapshot(&snapshot)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  return {}, {}, .Unknown
 }
 if e != .None { return {}, {}, e }
 if snapshot.kind == .Delete { return {}, {}, .Missing }
 source := Change_Source{bytes = snapshot.bytes, bundle_body = snapshot.body, allocator = a}
 snapshot.bytes, snapshot.body = nil, nil
 return source, {snapshot.revision, snapshot.instance}, .None
}

Registration_Preview :: struct {
 digests: Digest_Pair,
 view: host.View,
 content: Content_Kind,
 parameters: u32,
 agents, commands, plugins, natives: u32,
 declarations: [64]fp.Parameter_Name,
 declaration_count: int,
}

// Runs the same compiler and bundle projection as apply without writing.
preview_registration :: proc(item: Change_Item, a: mem.Allocator) -> (Registration_Preview, fp.Diagnostic, Error) {
 items := [1]Change_Item{item}
 if e := validate_change({intent = .Import, items = items[:]}); e != .None { return {}, {}, e }
 scratch: Definition_Scratch
 arena := definition_scratch_open(&scratch, a)
 defer _ = definition_scratch_close(&scratch)
 definition, diagnostic, e := compile_definition(item.id, item.bytes, item.bundle_body, item.inputs, a, arena)
 if e != .None { return {}, diagnostic, e }
 defer if definition.plan != nil { fp.release(&definition.plan) }
 result := Registration_Preview{digests = {definition.revision, definition.instance}, content = definition.kind}
 if sum, ok := fp.summary(&definition.plan); ok {
  result.parameters = sum.parameters
  result.agents, result.commands, result.plugins, result.natives = sum.agents, sum.commands, sum.plugins, sum.natives
  if item.bundle_body == nil {
   n, code := fp.declared_parameters(item.bytes, &result.declarations, a)
   if code == .None { result.declaration_count = n }
  }
 }
 if pe := project_definition(&definition, &result.view); pe != .None { return {}, {}, pe }
 if !definition_scratch_close(&scratch) { return {}, {}, .Out_Of_Memory }
 return result, {}, .None
}

// The publication precondition is available even when the head needs inputs.
registration_head :: proc(o: ^Owner, caller: Caller, id: string, a: mem.Allocator) -> (Head, bool, bool, Error) {
 if !caller.read || !valid_principal(caller.principal) { return {}, false, false, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined || !valid_id(id) { return {}, false, false, .Invalid_Input }
 if e := check_layout(o.db, o.root.authority); e != .None { return {}, false, false, e }
 head, exists, e := query_head(o, id)
 if e != .None || !exists || !head.live { return head, exists, false, e }
 snapshot, se := read_snapshot(o, head.key, a)
 defer release_snapshot(&snapshot)
 if se != .None { return {}, false, false, se }
 if snapshot.kind == .Delete { return {}, false, false, .Damaged_Snapshot }
 // query_head returns the supplied ID view, under the caller's owner.
 return head, true, snapshot.body != nil, .None
}
