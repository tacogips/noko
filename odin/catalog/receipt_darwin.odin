package catalog

import "core:mem"

// The caller holds a read transaction and has checked the bound authority.
@(private)
query_receipt :: proc(o: ^Owner, caller: Caller, request: Request_ID, fingerprint: ^Digest, a: mem.Allocator) -> (Receipt, Error) {
 if o == nil || o.db == nil || request == (Request_ID{}) { return {}, .Invalid_Input }
 if !valid_principal(caller.principal) { return {}, .Unauthorized }
 if err := sql_check_authority(o.db, o.root.authority); err != .None { return {}, err }
 stmt, err := sql_prepare(o.db, "SELECT fingerprint, commit_id FROM receipts WHERE principal=?1 AND request=?2")
 if err != .None { return {}, err }
 defer _ = sql_finish(stmt)
 request_copy := request
 err = sql_bind_text(stmt, 1, caller.principal)
 if err == .None { err = sql_bind_blob(stmt, 2, request_copy[:]) }
 if err != .None { return {}, err }
 rc := sqlite3_step(stmt)
 if rc == SQLITE_DONE {
  // A publication cannot reuse the key of a history cleanup.
  if fingerprint != nil {
   used, ue := retention_key_used(o.db, caller.principal, request)
   if ue != .None { return {}, ue }
   if used { return {}, .Request_Conflict }
  }
  return {}, .Missing
 }
 if rc != SQLITE_ROW { return {}, sql_error(rc) }
 stored: Digest
 n, e := sql_column_blob(stmt, 0, stored[:])
 if e != .None || n != len(stored) || sqlite3_column_type(stmt, 1) != SQLITE_INTEGER { return {}, .Corrupt }
 commit := sqlite3_column_int64(stmt, 1)
 if commit <= 0 || sqlite3_step(stmt) != SQLITE_DONE { return {}, .Corrupt }
 if fingerprint != nil && stored != fingerprint^ { return {}, .Request_Conflict }
 rows, re := sql_prepare(o.db, "SELECT i.position, i.id, i.seq, h.kind, h.commit_id, d.ordinal FROM receipt_items i JOIN history h ON h.id=i.id AND h.seq=i.seq JOIN heads d ON d.id=i.id WHERE i.commit_id=?1 ORDER BY i.position")
 if re != .None { return {}, re }
 defer _ = sql_finish(rows)
 re = sql_error(sqlite3_bind_int64(rows, 1, commit))
 if re != .None { return {}, re }
 result := Receipt{key = request, commit = commit, allocator = a}
 items, re_alloc := make([]Receipt_Item, 8, a)
 result.items = items
 if re_alloc != nil { return {}, .Out_Of_Memory }
 count := 0
 success := false
 defer if !success { release_receipt(&result) }
 for {
  rc = sqlite3_step(rows)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { return {}, sql_error(rc) }
  if count >= 8 { return {}, .Corrupt }
  for col in ([5]i32{0, 2, 3, 4, 5}) { if sqlite3_column_type(rows, col) != SQLITE_INTEGER { return {}, .Corrupt } }
  position := sqlite3_column_int64(rows, 0); seq := sqlite3_column_int64(rows, 2)
  kind := sqlite3_column_int64(rows, 3); history_commit := sqlite3_column_int64(rows, 4); ordinal := sqlite3_column_int64(rows, 5)
  buf: [MAX_ID_BYTES]u8
  size, read_err := sql_column_text(rows, 1, buf[:])
  if read_err != .None || !valid_id(string(buf[:size])) || position != i64(count) || seq <= 0 || kind < 1 || kind > 5 || history_commit != commit || ordinal < 1 || ordinal > 4096 { return {}, .Corrupt }
  action := Intent(kind-1)
  if count > 0 && action != result.action { return {}, .Corrupt }
  result.action = action
  id, alloc_err := make([]u8, size, a)
  if alloc_err != nil { return {}, .Out_Of_Memory }
  copy(id, buf[:size])
  result.items[count] = {key = {authority = o.root.authority, id = string(id), sequence = seq}, ordinal = ordinal, live = action != .Delete}
  count += 1
 }
 if count == 0 { return {}, .Corrupt }
 if result.action == .Consolidate {
  if consolidation_err := check_consolidation_receipt(o.db, commit, count); consolidation_err != .None { return {}, consolidation_err }
 }
 result.items = result.items[:count]
 success = true
 return result, .None
}

// Position zero is the replacement. Every other item is a retired source of the
// same commit, and the commit owns no other role.
@(private)
check_consolidation_receipt :: proc(db: rawptr, commit: i64, count: int) -> Error {
 if count < CONSOLIDATE_MIN_SOURCES+1 || count > CONSOLIDATE_MAX_SOURCES+1 { return .Corrupt }
 queries := [2]cstring{
  "SELECT count(*) FROM receipt_items i JOIN activation a ON a.id=i.id AND a.seq=i.seq WHERE i.commit_id=?1 AND a.commit_id=?1 AND ((i.position=0 AND a.role=1) OR (i.position>0 AND a.role=2 AND a.active=0))",
  "SELECT count(*) FROM activation WHERE commit_id=?1 AND role<>0",
 }
 for query in queries {
  stmt, err := sql_prepare(db, query)
  if err != .None { return .Corrupt }
  err = sql_error(sqlite3_bind_int64(stmt, 1, commit))
  matched := err == .None && sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_type(stmt, 0) == SQLITE_INTEGER && sqlite3_column_int64(stmt, 0) == i64(count)
  finished := sql_finish(stmt)
  if !matched || finished != .None { return .Corrupt }
 }
 return .None
}

release_receipt :: proc(receipt: ^Receipt) {
 if receipt == nil { return }
 for item in receipt.items { if len(item.key.id) > 0 { delete(transmute([]u8)item.key.id, receipt.allocator) } }
 if receipt.items != nil { delete(receipt.items, receipt.allocator) }
 receipt^ = {}
}

// Allocate the complete caller-owned result before mutating durable state.
@(private)
receipt_from_heads :: proc(request: Request_ID, action: Intent, commit: i64, heads: []Head, a: mem.Allocator) -> (Receipt, Error) {
 if len(heads) == 0 || len(heads) > 8 || commit <= 0 { return {}, .Invalid_Input }
 result := Receipt{key = request, action = action, commit = commit, allocator = a}
 items, err := make([]Receipt_Item, len(heads), a)
 if err != nil { return {}, .Out_Of_Memory }
 result.items = items
 success := false
 defer if !success { release_receipt(&result) }
 for head, i in heads {
  if !valid_id(head.key.id) || head.key.sequence <= 0 { return {}, .Invalid_Input }
  id, alloc_err := make([]u8, len(head.key.id), a)
  if alloc_err != nil { return {}, .Out_Of_Memory }
  copy(id, transmute([]u8)head.key.id)
  result.items[i] = {key = {authority = head.key.authority, id = string(id), sequence = head.key.sequence}, ordinal = head.ordinal, live = head.live}
 }
 success = true
 return result, .None
}

// Caller owns the transaction and rolls it back on any error.
@(private)
store_receipt :: proc(o: ^Owner, caller: Caller, change: Change, fingerprint: Digest, receipt: Receipt) -> Error {
 if o == nil || o.db == nil { return .Invalid_Input }
 if err := validate_change_authority(o.root.authority, caller, receipt.key, change); err != .None { return err }
 if receipt.commit <= 0 || len(receipt.items) != len(change.items) || receipt.action != change.intent { return .Invalid_Input }
 return insert_receipt(o, caller.principal, fingerprint, change.reason, receipt)
}

// Both writers share these rows. The caller owns the transaction.
@(private)
insert_receipt :: proc(o: ^Owner, principal: string, fingerprint: Digest, reason: string, receipt: Receipt) -> Error {
 stmt, err := sql_prepare(o.db, "INSERT INTO receipts(principal,request,fingerprint,reason,commit_id) VALUES(?1,?2,?3,?4,?5)")
 if err != .None { return err }
 request := receipt.key
 digest := fingerprint
 err = sql_bind_text(stmt, 1, principal)
 if err == .None { err = sql_bind_blob(stmt, 2, request[:]) }
 if err == .None { err = sql_bind_blob(stmt, 3, digest[:]) }
 if err == .None { err = sql_bind_text(stmt, 4, reason) }
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 5, receipt.commit)) }
 if err == .None { err = sql_error(sqlite3_step(stmt)) }
 finished := sql_finish(stmt)
 if err != .None { return err }
 if finished != .None { return finished }
 for item, i in receipt.items {
  stmt, err = sql_prepare(o.db, "INSERT INTO receipt_items(commit_id,position,id,seq) VALUES(?1,?2,?3,?4)")
  if err != .None { return err }
  err = sql_error(sqlite3_bind_int64(stmt, 1, receipt.commit))
  if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, i64(i))) }
  if err == .None { err = sql_bind_text(stmt, 3, item.key.id) }
  if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 4, item.key.sequence)) }
  if err == .None { err = sql_error(sqlite3_step(stmt)) }
  finished = sql_finish(stmt)
  if err != .None { return err }
  if finished != .None { return finished }
 }
 return .None
}
