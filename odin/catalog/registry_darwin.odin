package catalog

// Durable reads and the one publication transaction of the workflow registry
// roots. Every decision is taken under the writer lock by registry_decide.

import "core:mem"
import "core:strings"
import "core:time"

REGISTRY_REASON :: "graphql workflow registry"

// One live user workflow. id is owned by the allocator of the read.
Registry_Head :: struct { id: string, sequence: i64, active, claimed: bool }

// bytes is filled only when the caller asked for source and holds that right.
Registry_Detail :: struct { head: Registry_Head, bytes: []u8 }

// Strings and bytes are borrowed for the call. bytes is empty for a delete.
// active applies to a register only.
Registry_Request :: struct {
 operation: Registry_Operation,
 id: string,
 expected: Snapshot,
 bytes: []u8,
 active: bool,
}

// All live user workflows in catalog order from one consistent read.
registry_heads :: proc(o: ^Owner, caller: Caller, a: mem.Allocator) -> (result: []Registry_Head, err: Error) {
 if !caller.read || !valid_principal(caller.principal) { return nil, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return nil, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return nil, e }
 defer if sql_rollback(o.db) != .None { o.quarantined = true; result = nil; err = .Unknown }
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return nil, e }
 if e := check_layout(o.db, o.root.authority); e != .None { return nil, e }
 stmt, se := sql_prepare(o.db, "SELECT id FROM heads WHERE live=1 AND ownership=1 ORDER BY id COLLATE BINARY")
 if se != .None { return nil, se }
 defer _ = sql_finish(stmt)
 ids := make([dynamic]string, a)
 for {
  rc := sqlite3_step(stmt)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { return nil, sql_error(rc) }
  buf: [MAX_ID_BYTES]u8
  n, ce := sql_column_text(stmt, 0, buf[:])
  if ce != .None || !valid_id(string(buf[:n])) || len(ids) >= MAX_IDS { return nil, .Corrupt }
  id, ae := strings.clone(string(buf[:n]), a)
  if ae != nil { return nil, .Out_Of_Memory }
  if _, pe := append(&ids, id); pe != nil { return nil, .Out_Of_Memory }
 }
 heads, he := make([]Registry_Head, len(ids), a)
 if he != nil { return nil, .Out_Of_Memory }
 for id, i in ids {
  head, exists, qe := query_head(o, id)
  if qe != .None { return nil, qe }
  if !exists || !head.live || !head.user_owned { return nil, .Corrupt }
  heads[i] = {id = id, sequence = head.key.sequence, active = !head.inactive, claimed = head.claimed}
 }
 return heads, .None
}

// One live user workflow. Source requires both read and source rights and is
// hash checked before it is returned.
registry_detail :: proc(o: ^Owner, caller: Caller, id: string, with_source: bool, a: mem.Allocator) -> (result: Registry_Detail, err: Error) {
 if !caller.read || (with_source && !caller.source) || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 if !valid_id(id) { return {}, .Missing }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 defer if sql_rollback(o.db) != .None { o.quarantined = true; result = {}; err = .Unknown }
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return {}, e }
 if e := check_layout(o.db, o.root.authority); e != .None { return {}, e }
 head, exists, qe := query_head(o, id)
 if qe != .None { return {}, qe }
 if !exists || !head.live || !head.user_owned { return {}, .Missing }
 stored_id, ie := strings.clone(id, a)
 if ie != nil { return {}, .Out_Of_Memory }
 result.head = {id = stored_id, sequence = head.key.sequence, active = !head.inactive, claimed = head.claimed}
 if with_source {
  snapshot, se := read_snapshot(o, head.key, a)
  if se == .Missing { return {}, .Damaged_Snapshot }
  if se != .None { return {}, se }
  if snapshot.kind == .Delete { release_snapshot(&snapshot); return {}, .Damaged_Snapshot }
  result.bytes = snapshot.bytes
  snapshot.bytes = nil
 }
 return result, .None
}

// One live user workflow with the digest of its verified current source. bytes
// is filled only when the caller asked for source and holds that right.
Registry_Summary :: struct { head: Registry_Head, revision: Digest, bytes: []u8 }

release_registry_summaries :: proc(items: []Registry_Summary, a: mem.Allocator) {
 for item in items {
  delete(item.head.id, a)
  if item.bytes != nil { delete(item.bytes, a) }
 }
 delete(items, a)
}

// All live user workflows in catalog order from one consistent read. Every
// content is hash checked and nothing is compiled.
registry_summaries :: proc(o: ^Owner, caller: Caller, with_source: bool, a: mem.Allocator) -> (result: []Registry_Summary, err: Error) {
 if !caller.read || (with_source && !caller.source) || !valid_principal(caller.principal) { return nil, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return nil, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return nil, e }
 local, failure := registry_summaries_in_transaction(o, with_source, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_registry_summaries(local, a)
  return nil, .Unknown
 }
 if failure != .None { release_registry_summaries(local, a); return nil, failure }
 return local, .None
}

@(private)
registry_summaries_in_transaction :: proc(o: ^Owner, with_source: bool, a: mem.Allocator) -> (result: []Registry_Summary, err: Error) {
 items := make([dynamic]Registry_Summary, a)
 success := false
 defer if !success { release_registry_summaries(items[:], a) }
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return nil, e }
 if e := check_layout(o.db, o.root.authority); e != .None { return nil, e }
 stmt, se := sql_prepare(o.db, "SELECT id FROM heads WHERE live=1 AND ownership=1 ORDER BY id COLLATE BINARY")
 if se != .None { return nil, se }
 defer _ = sql_finish(stmt)
 for {
  rc := sqlite3_step(stmt)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { return nil, sql_error(rc) }
  buf: [MAX_ID_BYTES]u8
  n, ce := sql_column_text(stmt, 0, buf[:])
  if ce != .None || !valid_id(string(buf[:n])) || len(items) >= MAX_IDS { return nil, .Corrupt }
  head, exists, qe := query_head(o, string(buf[:n]))
  if qe != .None { return nil, qe }
  if !exists || !head.live || !head.user_owned { return nil, .Corrupt }
  snapshot, re := read_snapshot(o, head.key, a)
  if re == .Missing { return nil, .Damaged_Snapshot }
  if re != .None { return nil, re }
  defer release_snapshot(&snapshot)
  if snapshot.kind == .Delete { return nil, .Damaged_Snapshot }
  id, ae := strings.clone(string(buf[:n]), a)
  if ae != nil { return nil, .Out_Of_Memory }
  item := Registry_Summary{head = {id = id, sequence = head.key.sequence, active = !head.inactive, claimed = head.claimed}, revision = snapshot.revision}
  if with_source { item.bytes = snapshot.bytes; snapshot.bytes = nil }
  if _, pe := append(&items, item); pe != nil {
   delete(id, a)
   if item.bytes != nil { delete(item.bytes, a) }
   return nil, .Out_Of_Memory
  }
 }
 success = true
 return items[:], .None
}

// Decide and publish in one immediate transaction. A non Publish outcome or an
// error other than Unknown leaves the store unchanged. Unknown means the commit
// outcome must be established by reopening. sequence is the published one.
registry_publish :: proc(o: ^Owner, caller: Caller, request: Registry_Request, a: mem.Allocator) -> (sequence: i64, outcome: Registry_Outcome, err: Error) {
 if o == nil || o.db == nil || o.quarantined { return 0, .Publish, .Invalid_Input }
 intent := registry_intent(request.operation)
 item := Change_Item{id = request.id, bytes = request.bytes}
 if request.operation != .Register { item.expected = request.expected }
 items := [1]Change_Item{item}
 change := Change{intent = intent, items = items[:], reason = REGISTRY_REASON}
 key: Request_ID
 arc4random_buf(&key[0], len(key))
 now := time.tick_now()
 guard := Operation_Guard{started = now, last = now, cancelled = o.cancel}
 if e := guard_check(&guard); e != .None { return 0, .Publish, e }
 identity, valid := validate_identity(o.root.store_fd, o.candidate_fd, "catalog.sqlite", false)
 if !valid || identity != o.identity { return 0, .Publish, .Corrupt }
 prepared := [1]Prepared_Revision{{fence = -1}}
 defer release_prepared(prepared[:])
 if e := sql_execute(o.db, "BEGIN IMMEDIATE"); e != .None { return 0, .Publish, e }
 active := true
 defer if active { if sql_rollback(o.db) != .None { o.quarantined = true; err = .Unknown } }
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return 0, .Publish, e }
 if e := check_layout(o.db, o.root.authority); e != .None { return 0, .Publish, e }
 head, exists, qe := query_head(o, request.id)
 if qe != .None { return 0, .Publish, qe }
 ids: i64 = 1 if request.operation == .Register && !exists else 0
 limits, le := load_limits(o.db, 1, ids)
 if le != .None && le != .Full { return 0, .Publish, le }
 expected := request.expected
 if request.operation == .Register { expected = Snapshot{authority = o.root.authority, id = request.id} }
 decision := registry_decide({
  operation = request.operation, live_principal = valid_principal(caller.principal), author = caller.author, delete = caller.delete,
  input_valid = validate_change(change) == .None, capacity = le == .None,
  exists = exists, head = head, expected = expected, ordinal = limits.max_ordinal + 1, exclusive_fence = true,
 })
 if decision.outcome != .Publish { return 0, decision.outcome, .None }
 fingerprint, fe := change_fingerprint(o.root.authority, caller, key, change)
 if fe != .None { return 0, .Publish, fe }
 pin_identity := File_Identity{device = o.root.device, inode = o.root.inode}
 if e := prepare_change(o, change, limits.max_ordinal + 1, o.root.store_fd, pin_identity, prepared[:], a); e != .None { return 0, .Publish, e }
 heads := [1]Head{prepared[0].head}
 receipt, re := receipt_from_heads(key, intent, limits.high_water + 1, heads[:], a)
 if re != .None { return 0, .Publish, re }
 defer release_receipt(&receipt)
 if e := publish_prepared(o, caller, change, fingerprint, prepared[:], receipt, limits.high_water); e != .None { return 0, .Publish, e }
 marked := false
 if request.operation == .Register && !request.active {
  did, ae := write_activation(o, heads[0], false)
  if ae != .None { return 0, .Publish, ae }
  marked = did
 }
 if e := commit_publication(o, &guard, &active); e != .None { return 0, .Publish, e }
 if marked { o.activation = true }
 return heads[0].key.sequence, .Publish, .None
}
