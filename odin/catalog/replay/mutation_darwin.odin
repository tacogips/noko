package main

import "core:fmt"
import "core:mem"
import catalog ".."

// mutation dispatches only input values; the returned reply flag represents delivery.
mutation :: proc(f: ^Fixture, input: Input, a: mem.Allocator) -> (accepted, reply: bool) {
 name, document, ok := fixture_document(input.id, input.value)
 if !ok || input.writer < 0 || input.writer > 1 || input.request < 0 || input.request > 2 { return }
 principals := [2]string{"writer-0", "writer-1"}
 caller := catalog.Caller{principal = principals[input.writer], read = true, source = true, author = true, delete = true}
 key: catalog.Request_ID
 key[0] = u8(input.writer + 1)
 key[1] = u8(input.request + 1)
 authority := f.owner.root.authority
 if input.authority != 1 {
  foreign_authority := authority
  foreign_authority[0] = foreign_authority[0] ~ 1
  guard_item := [1]catalog.Change_Item{{id = name, expected = {authority = foreign_authority, id = name, sequence = 1}}}
  guard := catalog.Change{intent = .Update, items = guard_item[:], reason = "binding"}
  if catalog.validate_change_authority(authority, caller, key, guard) != .None { return }
 }
 item := catalog.Change_Item{id = name}
 change: catalog.Change
 switch input.op {
 case "create": change.intent = .Import; item.bytes = transmute([]u8)document
 case "update": change.intent = .Update; item.bytes = transmute([]u8)document
 case "delete": change.intent = .Delete
 case "restore": change.intent = .Restore
 case: return
 }
 if change.intent != .Import { item.expected = {authority = authority, id = name, sequence = input.base} }
 if change.intent == .Restore {
  cursor: catalog.Cursor
  for {
   page, err := catalog.read(&f.owner, caller, {kind = .Versions, id = name, limit = 100, cursor = cursor}, a)
   if err != .None { return }
   for entry in page.entries[:page.count] {
    if entry.kind == .Delete || entry.sequence > input.base { continue }
    candidate := catalog.Snapshot{authority = authority, id = name, sequence = entry.sequence}
    detail, de := catalog.detail(&f.owner, caller, name, candidate, true, a)
    if de == .None {
     matches := string(detail.bytes) == document
     catalog.release_detail(&detail)
     // Equal contents may occur in several revisions. Pick a stable target
     // so an identical symbolic retry has the same request fingerprint.
     if matches && (item.target.sequence == 0 || candidate.sequence > item.target.sequence) { item.target = candidate }
    }
   }
   cursor = page.next
   catalog.release_reply(&page)
   if cursor == (catalog.Cursor{}) { break }
  }
  // A valid but absent target lets the production transaction reject it.
  if item.target.sequence == 0 { item.target = {authority = authority, id = name, sequence = max(i64)} }
 }
 reason := fmt.tprintf("input base=%d value=%d", input.base, input.value)
 change.reason = reason
 items := [1]catalog.Change_Item{item}
 change.items = items[:]
 receipt, err := catalog.apply(&f.owner, caller, key, change, a)
 if err != .None { return }
 catalog.release_receipt(&receipt)
 return true, !input.lost
}
