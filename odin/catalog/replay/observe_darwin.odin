package main

import "core:mem"
import catalog ".."

Observed_Row :: struct { seq: i64, live: bool, content: i64, history: [3]i64, history_len: int }
Observed_Receipt :: struct { present: bool, commit: i64, id, seq: i64, action: catalog.Intent }
Observation :: struct {
 rows: [2]Observed_Row,
 receipts: [2][3]Observed_Receipt,
 selections: [2]Selection_Projection,
 commit: i64,
 accepted, reply: bool,
}

observe :: proc(f: ^Fixture, accepted, reply: bool, a: mem.Allocator) -> (out: Observation, ok: bool) {
 out.accepted = accepted; out.reply = reply
 caller := catalog.Caller{principal = "replay", read = true, source = true}
 page, err := catalog.read(&f.owner, caller, {kind = .List, limit = 100}, a)
 if err != .None { return {}, false }
 defer catalog.release_reply(&page)
 if page.next != (catalog.Cursor{}) || page.count > 2 { return {}, false }
 for &entry in page.entries[:page.count] {
  id := string(entry.id[:entry.id_len])
  if id != "alpha" && id != "beta" { return {}, false }
 }
 for id in 0..<2 {
  name, _, _ := fixture_document(i64(id), 0)
  history, he := catalog.read(&f.owner, caller, {kind = .Versions, id = name, limit = 100}, a)
  if he != .None { return {}, false }
  valid := history.next == (catalog.Cursor{}) && history.count <= 3
  for &entry, index in history.entries[:history.count] {
   seq := i64(history.count-index)
   if entry.sequence != seq || string(entry.id[:entry.id_len]) != name { valid = false; break }
   detail, de := catalog.detail(&f.owner, caller, name, {authority = f.owner.root.authority, id = name, sequence = seq}, true, a)
   if de != .None { valid = false; break }
   value: i64 = -1
   if entry.kind == .Delete {
    if len(detail.bytes) != 0 { valid = false }
   } else {
    for v in 0..<3 {
     _, document, _ := fixture_document(i64(id), i64(v))
     if string(detail.bytes) == document { value = i64(v) }
    }
    if value < 0 { valid = false }
   }
   if detail.sequence != seq || detail.commit != entry.commit || detail.kind != entry.kind { valid = false }
   catalog.release_detail(&detail)
   if entry.kind != .Delete {
    for j := out.rows[id].history_len; j > 0; j -= 1 { out.rows[id].history[j] = out.rows[id].history[j-1] }
    out.rows[id].history[0] = value
    out.rows[id].history_len += 1
   }
   if index == 0 { out.rows[id].seq = seq; out.rows[id].live = entry.kind != .Delete }
   if index == 0 || (index == 1 && !out.rows[id].live) { if value >= 0 { out.rows[id].content = value } }
  }
  catalog.release_reply(&history)
  if !valid { return {}, false }
 }
 for writer in 0..<2 {
  if f.selected[writer] {
   selection, valid := selection_projection(f, writer, a)
   if !valid { return {}, false }
   out.selections[writer] = selection
  }
  principals := [2]string{"writer-0", "writer-1"}
  for request in 0..<3 {
   key: catalog.Request_ID
   key[0] = u8(writer+1); key[1] = u8(request+1)
   receipt, re := catalog.read(&f.owner, {principal = principals[writer], read = true}, {kind = .Lookup, request = key}, a)
   if re == .Missing { continue }
   if re != .None { return {}, false }
   valid := len(receipt.receipt.items) == 1 && receipt.receipt.commit > 0
   if valid {
    item := receipt.receipt.items[0]
    id: i64 = -1
    if item.key.id == "alpha" { id = 0 } else if item.key.id == "beta" { id = 1 }
    if id < 0 || item.key.authority != f.owner.root.authority || item.key.sequence <= 0 { valid = false } else {
     out.receipts[writer][request] = {true, receipt.receipt.commit, id, item.key.sequence, receipt.receipt.action}
     out.commit = max(out.commit, receipt.receipt.commit)
    }
   }
   catalog.release_reply(&receipt)
   if !valid { return {}, false }
  }
 }
 return out, true
}
