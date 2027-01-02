package catalog

// Durable reads and the one publication transaction of the workflow registry
// roots. Every decision is taken under the writer lock by registry_decide.

import "core:mem"
import "core:strings"
import "core:time"

REGISTRY_REASON :: "graphql workflow registry"

// One live user workflow. id is owned by the allocator of the read.
Registry_Head :: struct { id: string, sequence: i64, active, claimed: bool }

// Kind and digests are filled only after source or complete-file validation.
// Source bytes are transferred only on request with source authority.
Registry_Detail :: struct {
 head: Registry_Head,
 content_kind: Content_Kind,
 revision, instance: Digest,
 bytes: []u8,
}

// Strings and bytes are borrowed for the call. bytes is empty for a delete.
// active applies to a register only.
Registry_Request :: struct {
 operation: Registry_Operation,
 id: string,
 expected: Snapshot,
 bytes: []u8,
 active: bool,
}

release_registry_heads :: proc(heads: []Registry_Head, a: mem.Allocator) {
 for head in heads { delete(head.id, a) }
 delete(heads, a)
}

// All live user workflows in catalog order from one consistent read. The result
// is owned by the caller only when there is no error.
registry_heads :: proc(o: ^Owner, caller: Caller, a: mem.Allocator) -> (result: []Registry_Head, err: Error) {
 if !caller.read || !valid_principal(caller.principal) { return nil, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return nil, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return nil, e }
 local, failure := registry_heads_in_transaction(o, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_registry_heads(local, a)
  return nil, .Unknown
 }
 if failure != .None { release_registry_heads(local, a); return nil, failure }
 return local, .None
}

@(private)
registry_heads_in_transaction :: proc(o: ^Owner, a: mem.Allocator) -> (result: []Registry_Head, err: Error) {
 items := make([dynamic]Registry_Head, a)
 failure := collect_registry_heads(o, &items, a)
 exact: []Registry_Head
 if failure == .None {
  copied, ae := make([]Registry_Head, len(items), a)
  if ae != nil {
   failure = .Out_Of_Memory
  } else {
   copy(copied, items[:])
   exact = copied
  }
 }
 if failure != .None { for item in items { delete(item.id, a) } }
 delete(items)
 return exact, failure
}

// Every id appended to items is owned by it, also on failure.
@(private)
collect_registry_heads :: proc(o: ^Owner, items: ^[dynamic]Registry_Head, a: mem.Allocator) -> Error {
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return e }
 if e := check_layout(o.db, o.root.authority); e != .None { return e }
 stmt, se := sql_prepare(o.db, "SELECT id FROM heads WHERE live=1 AND ownership=1 ORDER BY id COLLATE BINARY")
 if se != .None { return se }
 defer _ = sql_finish(stmt)
 for {
  rc := sqlite3_step(stmt)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { return sql_error(rc) }
  buf: [MAX_ID_BYTES]u8
  n, ce := sql_column_text(stmt, 0, buf[:])
  if ce != .None || !valid_id(string(buf[:n])) || len(items) >= MAX_IDS { return .Corrupt }
  head, exists, qe := query_head(o, string(buf[:n]))
  if qe != .None { return qe }
  if !exists || !head.live || !head.user_owned { return .Corrupt }
  id, ae := strings.clone(string(buf[:n]), a)
  if ae != nil { return .Out_Of_Memory }
  item := Registry_Head{id = id, sequence = head.key.sequence, active = !head.inactive, claimed = head.claimed}
  if _, pe := append(items, item); pe != nil {
   delete(id, a)
   return .Out_Of_Memory
  }
 }
 return .None
}

// Releases what registry_detail returned.
release_registry_detail :: proc(detail: ^Registry_Detail, a: mem.Allocator) {
 delete(detail.head.id, a)
 if detail.bytes != nil { delete(detail.bytes, a) }
 detail^ = {}
}

// One live user workflow. Source requires both read and source rights and is
// hash checked before it is returned.
registry_detail :: proc(o: ^Owner, caller: Caller, id: string, with_source: bool, a: mem.Allocator, require_complete_file := false) -> (result: Registry_Detail, err: Error) {
 if !caller.read || ((with_source || require_complete_file) && !caller.source) || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 if !valid_id(id) { return {}, .Missing }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 local: Registry_Detail
 failure := registry_detail_in_transaction(o, id, with_source, &local, a, require_complete_file)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_registry_detail(&local, a)
  return {}, .Unknown
 }
 if failure != .None { release_registry_detail(&local, a); return {}, failure }
 return local, .None
}

// out owns whatever it holds, also on failure.
@(private)
registry_detail_in_transaction :: proc(o: ^Owner, id: string, with_source: bool, out: ^Registry_Detail, a: mem.Allocator, require_complete_file := false) -> Error {
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return e }
 if e := check_layout(o.db, o.root.authority); e != .None { return e }
 head, exists, qe := query_head(o, id)
 if qe != .None { return qe }
 if !exists || !head.live || !head.user_owned { return .Missing }
 stored_id, ie := strings.clone(id, a)
 if ie != nil { return .Out_Of_Memory }
 out.head = {id = stored_id, sequence = head.key.sequence, active = !head.inactive, claimed = head.claimed}
 if with_source || require_complete_file {
  snapshot, se := read_snapshot(o, head.key, a)
  if se == .Missing { return .Damaged_Snapshot }
  if se != .None { return se }
  defer release_snapshot(&snapshot)
  if snapshot.kind == .Delete { return .Damaged_Snapshot }
  if require_complete_file && snapshot.tag == 2 { return .Unsupported }
  out.content_kind = snapshot.content_kind
  out.revision, out.instance = snapshot.revision, snapshot.instance
  if with_source { out.bytes, snapshot.bytes = snapshot.bytes, nil }
 }
 return .None
}

// One live user workflow with the digest of its verified current source. bytes
// is filled only when the caller asked for source and holds that right.
Registry_Summary :: struct { head: Registry_Head, revision: Digest, bytes: []u8 }

release_registry_summaries :: proc(items: []Registry_Summary, a: mem.Allocator) {
 release_summary_members(items, a)
 delete(items, a)
}

@(private)
release_summary_members :: proc(items: []Registry_Summary, a: mem.Allocator) {
 for item in items {
  delete(item.head.id, a)
  if item.bytes != nil { delete(item.bytes, a) }
 }
}

// All live user workflows in catalog order from one consistent read. Every
// content is hash checked. Only worker source reads compile definitions.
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

// The rows move to an exact slice: a slice of the growing array would be
// released with less than the size it was allocated with.
@(private)
registry_summaries_in_transaction :: proc(o: ^Owner, with_source: bool, a: mem.Allocator) -> (result: []Registry_Summary, err: Error) {
 items := make([dynamic]Registry_Summary, a)
 failure := collect_registry_summaries(o, with_source, &items, a)
 exact: []Registry_Summary
 if failure == .None {
  copied, ae := make([]Registry_Summary, len(items), a)
  if ae != nil {
   failure = .Out_Of_Memory
  } else {
   copy(copied, items[:])
   exact = copied
  }
 }
 if failure != .None { release_summary_members(items[:], a) }
 delete(items)
 return exact, failure
}

// Every row appended to items owns its id and bytes, also on failure.
@(private)
collect_registry_summaries :: proc(o: ^Owner, with_source: bool, items: ^[dynamic]Registry_Summary, a: mem.Allocator) -> Error {
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return e }
 if e := check_layout(o.db, o.root.authority); e != .None { return e }
 stmt, se := sql_prepare(o.db, "SELECT id FROM heads WHERE live=1 AND ownership=1 ORDER BY id COLLATE BINARY")
 if se != .None { return se }
 defer _ = sql_finish(stmt)
 for {
  rc := sqlite3_step(stmt)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { return sql_error(rc) }
  buf: [MAX_ID_BYTES]u8
  n, ce := sql_column_text(stmt, 0, buf[:])
  if ce != .None || !valid_id(string(buf[:n])) || len(items) >= MAX_IDS { return .Corrupt }
  head, exists, qe := query_head(o, string(buf[:n]))
  if qe != .None { return qe }
  if !exists || !head.live || !head.user_owned { return .Corrupt }
  snapshot, re := read_snapshot(o, head.key, a, validate_worker = with_source)
  if re == .Missing { return .Damaged_Snapshot }
  if re != .None { return re }
  defer release_snapshot(&snapshot)
  if snapshot.kind == .Delete { return .Damaged_Snapshot }
  id, ae := strings.clone(string(buf[:n]), a)
  if ae != nil { return .Out_Of_Memory }
  item := Registry_Summary{head = {id = id, sequence = head.key.sequence, active = !head.inactive, claimed = head.claimed}, revision = snapshot.revision}
  if with_source { item.bytes = snapshot.bytes; snapshot.bytes = nil }
  if _, pe := append(items, item); pe != nil {
   delete(id, a)
   if item.bytes != nil { delete(item.bytes, a) }
   return .Out_Of_Memory
  }
 }
 return .None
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
 sequence, outcome, err = publish_registry_change(o, caller, request, change, key, &guard, prepared[:], &active, a)
 // A rollback that cannot complete replaces whatever the body decided.
 if active && sql_rollback(o.db) != .None {
  o.quarantined = true
  return 0, .Publish, .Unknown
 }
 return sequence, outcome, err
}

// The body of the immediate transaction. active is cleared once no rollback is
// owed. The caller releases prepared after that.
@(private)
publish_registry_change :: proc(o: ^Owner, caller: Caller, request: Registry_Request, change: Change, key: Request_ID, guard: ^Operation_Guard, prepared: []Prepared_Revision, active: ^bool, a: mem.Allocator) -> (sequence: i64, outcome: Registry_Outcome, err: Error) {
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
 if e := prepare_change(o, change, limits.max_ordinal + 1, o.root.store_fd, pin_identity, prepared, a); e != .None { return 0, .Publish, e }
 heads := [1]Head{prepared[0].head}
 receipt, re := receipt_from_heads(key, change.intent, limits.high_water + 1, heads[:], a)
 if re != .None { return 0, .Publish, re }
 defer release_receipt(&receipt)
 if e := publish_prepared(o, caller, change, fingerprint, prepared, receipt, limits.high_water); e != .None { return 0, .Publish, e }
 marked := false
 if request.operation == .Register && !request.active {
  did, ae := write_activation(o, heads[0], false)
  if ae != .None { return 0, .Publish, ae }
  marked = did
 }
 if e := commit_publication(o, guard, active); e != .None { return 0, .Publish, e }
 if marked { o.activation = true }
 return heads[0].key.sequence, .Publish, .None
}
