#+build darwin
package catalog

// An all-or-nothing import of up to eight definitions. New workflows share one
// Import receipt and each overwrite has one Update receipt, in one transaction.
// See docs/migration/noko-operator-gaps.md.

import "core:mem"
import "core:time"
import wcli "../workflowcli"

IMPORT_REASON :: "workflow import"

// Borrowed for the call.
Import_Entry :: struct {
 id: string,
 bytes: []u8,
}
Import_Record :: struct {
 sequence: i64,
 revision: Digest,
}
Import_Refusal :: struct {
 at: int,
 outcome: wcli.Import_Outcome,
 refused: bool,
}

// records has one slot per entry in input order. It is written only after a
// confirmed commit. A refusal or an error other than Unknown changes nothing.
import_batch :: proc(o: ^Owner, caller: Caller, entries: []Import_Entry, overwrite: bool, records: []Import_Record, a: mem.Allocator) -> (refusal: Import_Refusal, err: Error) {
 limit := default_limits()
 if o == nil || o.db == nil || o.quarantined || len(entries) == 0 || len(entries) > limit.max_items || len(records) != len(entries) { return {}, .Invalid_Input }
 total := 0
 for entry in entries {
  if !valid_id(entry.id) || len(entry.bytes) > limit.max_item_bytes { return {}, .Invalid_Input }
  total += len(entry.bytes)
 }
 if total > limit.max_total_bytes { return {}, .Invalid_Input }
 if !valid_principal(caller.principal) || !caller.author { return {}, .Unauthorized }
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 if err = guard_check(&guard); err != .None { return }
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return {}, .Corrupt }
 prepared: [8]Prepared_Revision
 for &p in prepared { p.fence = -1 }
 defer release_prepared(prepared[:])
 // apply raises this point itself, so the shared helpers do not.
 _ = durability_fault("apply-before-begin-v1")
 if err = sql_execute(o.db, "BEGIN IMMEDIATE"); err != .None { return }
 active := true
 defer if active { if sql_rollback(o.db) != .None { o.quarantined = true } }
 if err = sql_check_authority(o.db, o.root.authority); err != .None { return }
 if err = check_layout(o.db, o.root.authority); err != .None { return }

 heads: [8]Head
 facts: [8]wcli.Import_Facts
 for entry, i in entries {
  head, exists, query_error := query_head(o, entry.id)
  if query_error != .None { return {}, query_error }
  heads[i] = head
  facts[i] = {present = exists, live = head.live, user_owned = head.user_owned, claimed = head.claimed}
  for earlier in entries[:i] {
   if earlier.id == entry.id { facts[i].repeated = true }
  }
 }
 outcome, at, admitted := wcli.import_plan(facts[:len(entries)], overwrite)
 if !admitted { return {at = at, outcome = outcome, refused = true}, .None }

 // Creates first, then overwrites, keeping input order within each group.
 order: [8]int
 creates, ordered := 0, 0
 for i in 0..<len(entries) {
  if !facts[i].present { order[ordered] = i; ordered += 1 }
 }
 creates = ordered
 for i in 0..<len(entries) {
  if facts[i].present { order[ordered] = i; ordered += 1 }
 }
 limits, limit_error := load_limits(o.db, i64(len(entries)), i64(creates))
 if limit_error != .None { return {}, limit_error }
 if limits.high_water > max(i64) - i64(limit.max_items) { return {}, .Full }

 items: [8]Change_Item
 for index, slot in order[:len(entries)] {
  items[slot] = {id = entries[index].id, bytes = entries[index].bytes}
  if slot >= creates { items[slot].expected = heads[index].key }
 }
 // The store directory is the trusted parent for ordinal pin files.
 pin_identity := File_Identity{device = o.root.device, inode = o.root.inode}
 // Every part is prepared before any part is published.
 parts: [8]Change
 starts: [8]int
 count := 0
 if creates > 0 {
  parts[count] = {intent = .Import, items = items[:creates], reason = IMPORT_REASON}
  starts[count] = 0
  count += 1
 }
 for slot in creates..<len(entries) {
  parts[count] = {intent = .Update, items = items[slot:slot+1], reason = IMPORT_REASON}
  starts[count] = slot
  count += 1
 }
 full_size := 0
 for part, i in parts[:count] {
  err = prepare_change(o, part, limits.max_ordinal+1, o.root.store_fd, pin_identity, prepared[starts[i]:starts[i]+len(part.items)], a)
  if err != .None { return }
  for p in prepared[starts[i]:starts[i]+len(part.items)] {
   full_size += bundle_cost(p.head.key.id,p.bytes,p.body)
   if full_size > limit.max_total_bytes { return {}, .Invalid_Input }
  }
 }

 high_water := limits.high_water
 for part, i in parts[:count] {
  group := prepared[starts[i]:starts[i]+len(part.items)]
  key: Request_ID
  arc4random_buf(&key[0], len(key))
  fingerprint, fingerprint_error := change_fingerprint(o.root.authority, caller, key, part)
  if fingerprint_error != .None { return {}, fingerprint_error }
  group_heads: [8]Head
  for p, j in group { group_heads[j] = p.head }
  receipt, receipt_error := receipt_from_heads(key, part.intent, high_water+1, group_heads[:len(group)], a)
  if receipt_error != .None { return {}, receipt_error }
  publish_error := publish_prepared(o, caller, part, fingerprint, group, receipt, high_water)
  release_receipt(&receipt)
  if publish_error != .None { return {}, publish_error }
  high_water += 1
  if i < count-1 { _ = durability_fault("import-between-parts-v1") }
 }
 if err = commit_publication(o, &guard, &active); err != .None { return }
 for index, slot in order[:len(entries)] {
  records[index] = {sequence = prepared[slot].head.key.sequence, revision = prepared[slot].revision}
 }
 return {}, .None
}
