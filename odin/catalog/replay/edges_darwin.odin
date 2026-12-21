package main

import "core:mem"
import catalog ".."

// Selection_Projection is derived from the retained selection and its revision.
Selection_Projection :: struct { pin, content: i64 }

selection_projection :: proc(f: ^Fixture, slot: int, a: mem.Allocator) -> (Selection_Projection, bool) {
 if slot < 0 || slot >= 2 || !f.selected[slot] { return {}, false }
 s := &f.selections[slot]
 caller := catalog.Caller{principal = "replay", read = true, source = true}
 detail, err := catalog.detail(&f.owner, caller, s.key.id, s.key, true, a)
 if err != .None { return {}, false }
 defer catalog.release_detail(&detail)
 for id in 0..<2 {
  for value in 0..<3 {
   name, document, _ := fixture_document(i64(id), i64(value))
   if s.key.id == name && string(detail.bytes) == document {
    return {i64(id+1), i64(value)}, true
   }
  }
 }
 return {}, false
}

selection_dispatch :: proc(f: ^Fixture, input: Input, a: mem.Allocator) -> (accepted, reply: bool) {
 if input.writer < 0 || input.writer >= 2 { return }
 slot := int(input.writer)
 if input.op == "finish" {
  if f.selected[slot] {
   if catalog.finish(&f.selections[slot]) != .None { return }
   f.selected[slot] = false
  }
  return true, true
 }
 if input.op != "pin" || f.selected[slot] { return }
 name, _, ok := fixture_document(input.id, 0)
 if !ok { return }
 authority := f.owner.root.authority
 if input.authority != 1 { authority[0] = authority[0] ~ 1 }
 caller := catalog.Caller{principal = "replay", read = true, source = true}
 selection, err := catalog.select_head_plan(&f.owner, caller, {authority = authority, id = name, sequence = input.base}, a)
 if err != .None { return }
 f.selections[slot] = selection
 f.selected[slot] = true
 return true, true
}

// The model's sequence bound is 3; this projection is a pure model boundary,
// not a claim that the SQLite owner rejects sequence 4.
bounded_decision :: proc(head: catalog.Head, input: Input, facts: catalog.Facts) -> catalog.Decision {
 expected := head.key
 expected.sequence = input.base
 if input.authority != 1 { expected.authority[0] = expected.authority[0] ~ 1 }
 intent: catalog.Intent
 switch input.op {
 case "create": intent = .Import
 case "update": intent = .Update
 case "delete": intent = .Delete
 case "restore": intent = .Restore
 case: return {.Missing, {}}
 }
 result := catalog.decide(head, intent, expected, facts)
 if result.error == .None && head.key.sequence >= 3 { return {.Full, {}} }
 return result
}
