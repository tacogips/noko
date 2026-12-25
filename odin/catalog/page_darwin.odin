package catalog

import "core:mem"

// Page entries own their ID storage inline, independent of SQLite statements.
Page_Entry :: struct { id: [MAX_ID_BYTES]u8, id_len: int, sequence, commit: i64, kind: Intent }
Cursor :: struct { authority: [16]u8, commit: i64, id: [MAX_ID_BYTES]u8, id_len: int, sequence: i64 }
Query_Kind :: enum { List, Versions, Lookup }
Query :: struct { kind: Query_Kind, id: string, limit: int, cursor: Cursor, request: Request_ID }
Reply :: struct { entries: []Page_Entry, count: int, next: Cursor, allocator: mem.Allocator, receipt: Receipt }

release_reply :: proc(r: ^Reply) {
 if r == nil { return }
 if r.entries != nil { delete(r.entries, r.allocator) }
 release_receipt(&r.receipt)
 r^ = {}
}

// Caller holds a stable read transaction and has checked authority.
@(private)
list_page :: proc(o: ^Owner, q: Query, commit: i64, a: mem.Allocator) -> (Reply, Error) {
 if q.cursor.id_len < 0 || q.cursor.id_len > MAX_ID_BYTES { return {}, .Invalid_Cursor }
 cursor := q.cursor
 after := string(cursor.id[:cursor.id_len])
 if q.cursor.id_len > 0 {
  if !valid_id(after) || q.cursor.authority != o.root.authority || q.cursor.sequence != 0 || q.cursor.commit < 0 { return {}, .Invalid_Cursor }
  if q.cursor.commit != commit { return {}, .Stale_Cursor }
 } else if q.cursor != (Cursor{}) { return {}, .Invalid_Cursor }
 stmt, e := sql_prepare(o.db, "SELECT h.id,h.seq,v.commit_id,v.kind FROM heads h JOIN history v ON v.id=h.id AND v.seq=h.seq WHERE h.live=1 AND h.id>?1 COLLATE BINARY ORDER BY h.id COLLATE BINARY LIMIT ?2")
 if e != .None { return {}, e }
 defer _ = sql_finish(stmt)
 e = sql_bind_text(stmt, 1, after)
 if e == .None { e = sql_error(sqlite3_bind_int64(stmt, 2, i64(q.limit+1))) }
 if e != .None { return {}, e }
 return collect_page(stmt, q.limit, o.root.authority, commit, false, a)
}

@(private)
versions_page :: proc(o: ^Owner, q: Query, a: mem.Allocator) -> (Reply, Error) {
 if !valid_id(q.id) { return {}, .Invalid_Input }
 cursor := q.cursor
 before := max(i64)
 if q.cursor != (Cursor{}) {
  if q.cursor.id_len < 1 || q.cursor.id_len > MAX_ID_BYTES || string(cursor.id[:cursor.id_len]) != q.id || q.cursor.authority != o.root.authority || q.cursor.commit != 0 || q.cursor.sequence <= 0 { return {}, .Invalid_Cursor }
  check, e := sql_prepare(o.db, "SELECT 1 FROM history WHERE id=?1 AND seq=?2")
  if e != .None { return {}, e }
  e = sql_bind_text(check, 1, q.id)
  if e == .None { e = sql_error(sqlite3_bind_int64(check, 2, q.cursor.sequence)) }
  rc: i32
  if e == .None { rc = sqlite3_step(check) }
  fin := sql_finish(check)
  if e != .None { return {}, e }
  if fin != .None { return {}, fin }
  if rc == SQLITE_DONE { return {}, .Invalid_Cursor }
  if rc != SQLITE_ROW { return {}, sql_error(rc) }
  before = q.cursor.sequence
 }
 stmt, e := sql_prepare(o.db, "SELECT id,seq,commit_id,kind FROM history WHERE id=?1 AND (?2=0 OR seq<?2) ORDER BY seq DESC LIMIT ?3")
 if e != .None { return {}, e }
 defer _ = sql_finish(stmt)
 e = sql_bind_text(stmt, 1, q.id)
 if before == max(i64) && q.cursor == (Cursor{}) { before = 0 }
 if e == .None { e = sql_error(sqlite3_bind_int64(stmt, 2, before)) }
 if e == .None { e = sql_error(sqlite3_bind_int64(stmt, 3, i64(q.limit+1))) }
 if e != .None { return {}, e }
 return collect_page(stmt, q.limit, o.root.authority, 0, true, a)
}

@(private)
collect_page :: proc(stmt: rawptr, limit: int, authority: [16]u8, commit: i64, versions: bool, a: mem.Allocator) -> (Reply, Error) {
 entries, err := make([]Page_Entry, limit, a)
 if err != nil { return {}, .Out_Of_Memory }
 result := Reply{entries = entries, allocator = a}
 success := false
 defer if !success { release_reply(&result) }
 count := 0
 for {
  rc := sqlite3_step(stmt)
  if rc == SQLITE_DONE { break }
  if rc != SQLITE_ROW { return {}, sql_error(rc) }
  if count == limit {
   last := entries[count-1]
   result.next = Cursor{authority = authority, commit = commit, id = last.id, id_len = last.id_len}
   if versions { result.next.sequence = last.sequence }
   break
  }
  n, e := sql_column_text(stmt, 0, entries[count].id[:])
  if e != .None || !valid_id(string(entries[count].id[:n])) { return {}, .Corrupt }
  for col in i32(1)..=i32(3) { if sqlite3_column_type(stmt, col) != SQLITE_INTEGER { return {}, .Corrupt } }
  seq := sqlite3_column_int64(stmt, 1); c := sqlite3_column_int64(stmt, 2); k := sqlite3_column_int64(stmt, 3)
  if seq <= 0 || c <= 0 || k < 1 || k > 5 { return {}, .Corrupt }
  entries[count].id_len = n; entries[count].sequence = seq; entries[count].commit = c; entries[count].kind = Intent(k-1)
  count += 1
 }
 result.count = count
 success = true
 return result, .None
}

// Read checks permission before any existence or cursor lookup.
read :: proc(o: ^Owner, caller: Caller, q: Query, a: mem.Allocator) -> (result: Reply, err: Error) {
 if !caller.read || !valid_principal(caller.principal) { return {}, .Unauthorized }
 if o == nil || o.db == nil || o.quarantined { return {}, .Invalid_Input }
 if q.kind != .Lookup && (q.limit < 1 || q.limit > MAX_PAGE_LIMIT) { return {}, .Invalid_Input }
 if e := sql_execute(o.db, "BEGIN"); e != .None { return {}, e }
 local, failure := read_in_transaction(o, caller, q, a)
 if sql_rollback(o.db) != .None {
  o.quarantined = true
  release_reply(&local)
  return {}, .Unknown
 }
 if failure != .None { release_reply(&local); return {}, failure }
 return local, .None
}

@(private)
read_in_transaction :: proc(o: ^Owner, caller: Caller, q: Query, a: mem.Allocator) -> (result: Reply, err: Error) {
 if e := sql_check_authority(o.db, o.root.authority); e != .None { return {}, e }
 switch q.kind {
 case .List:
  stmt, e := sql_prepare(o.db, "SELECT high_water FROM meta WHERE singleton=1")
  if e != .None { return {}, e }
  rc := sqlite3_step(stmt)
  if rc != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { _ = sql_finish(stmt); return {}, .Corrupt }
  commit := sqlite3_column_int64(stmt, 0)
  fin := sql_finish(stmt)
  if fin != .None { return {}, fin }
  return list_page(o, q, commit, a)
 case .Versions: return versions_page(o, q, a)
 case .Lookup:
  receipt, e := query_receipt(o, caller, q.request, nil, a)
  if e != .None { return {}, e }
  return Reply{receipt = receipt, allocator = a}, .None
 }
 return {}, .Invalid_Input
}
