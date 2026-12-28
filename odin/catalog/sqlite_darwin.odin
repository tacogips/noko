package catalog


// Private SQLite primitives. The owner serializes access and validates identity.
// The archive is Hako's pinned SQLite amalgamation (superseding D39's system
// libsqlite3 link, see impl-plans/noko-consolidated/design.md). It is produced
// by the locked mise task build:hako-sqlite before any linking task.
foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
 sqlite3_commit_hook :: proc "c" (db: rawptr, callback: proc "c" (rawptr) -> i32, arg: rawptr) -> rawptr ---
 sqlite3_progress_handler :: proc "c" (db: rawptr, count: i32, callback: proc "c" (rawptr) -> i32, arg: rawptr) ---
 sqlite3_open :: proc "c" (name: cstring, db: ^rawptr) -> i32 ---
 sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
 sqlite3_db_readonly :: proc "c" (db: rawptr, name: cstring) -> i32 ---
 sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
 sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
 sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
 sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
 sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
 sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
 sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
 sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
 sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
 sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
 sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
 sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
 sqlite3_limit :: proc "c" (db: rawptr, id, value: i32) -> i32 ---
 sqlite3_compileoption_used :: proc "c" (option: cstring) -> i32 ---
}

// SQLite primary result codes, column types and configuration identifiers.
@(private)
SQLITE_OK :: 0
@(private)
SQLITE_BUSY :: 5
@(private)
SQLITE_LOCKED :: 6
@(private)
SQLITE_NOMEM :: 7
@(private)
SQLITE_CORRUPT :: 11
@(private)
SQLITE_FULL :: 13
@(private)
SQLITE_NOTADB :: 26
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_PRIMARY_MASK :: 255
@(private)
SQLITE_INTEGER :: 1
@(private)
SQLITE_TEXT :: 3
@(private)
SQLITE_BLOB :: 4
@(private)
SQLITE_NULL :: 5
@(private)
SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION :: 1005
@(private)
SQLITE_DBCONFIG_DEFENSIVE :: 1010
@(private)
SQLITE_LIMIT_LENGTH :: 0

@(private)
sql_error :: proc(rc: i32) -> Error {
 switch rc & SQLITE_PRIMARY_MASK {
 case SQLITE_OK, SQLITE_ROW, SQLITE_DONE: return .None
 case SQLITE_BUSY, SQLITE_LOCKED: return .Busy
 case SQLITE_FULL: return .Full
 case SQLITE_NOMEM: return .Out_Of_Memory
 case SQLITE_CORRUPT, SQLITE_NOTADB: return .Corrupt
 case: return .Write_Failed
 }
}
@(private)
sql_prepare :: proc(db: rawptr, sql: cstring) -> (rawptr, Error) {
 stmt: rawptr
 rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
 return stmt, sql_error(rc)
}
@(private)
sql_bind_blob :: proc(stmt: rawptr, index: i32, value: []u8) -> Error {
 if len(value) > MAX_ITEM_BYTES {return .Invalid_Input}
 // SQLITE_TRANSIENT copies the bytes before returning.
 return sql_error(sqlite3_bind_blob(stmt, index, raw_data(value), i32(len(value)), rawptr(uintptr(max(uint)))))
}
@(private)
sql_bind_text :: proc(stmt: rawptr, index: i32, value: string) -> Error {
 if len(value) > MAX_ITEM_BYTES { return .Invalid_Input }
 // A non-nil pointer distinguishes empty text from SQL NULL.
 empty: u8
 data := raw_data(value)
 if len(value) == 0 { data = &empty }
 return sql_error(sqlite3_bind_text(stmt, index, data, i32(len(value)), rawptr(uintptr(max(uint)))))
}
@(private)
sql_column_text :: proc(stmt: rawptr, col: i32, out: []u8) -> (int, Error) {
 if sqlite3_column_type(stmt, col) != SQLITE_TEXT { return 0, .Corrupt }
 data := sqlite3_column_text(stmt, col)
 n := int(sqlite3_column_bytes(stmt, col))
 if n < 0 || n > MAX_ITEM_BYTES || n > len(out) || data == nil { return 0, .Corrupt }
 if n > 0 { copy(out[:n], ([^]u8)(data)[:n]) }
 return n, .None
}
@(private)
query_head :: proc(o: ^Owner, id: string) -> (Head, bool, Error) {
 if o == nil || o.db == nil || !valid_id(id) { return {}, false, .Invalid_Input }
 layout, layout_err := layout_of(o.db)
 if layout_err != .None { return {}, false, layout_err }
 // The current launch bit lives in heads when the marker exists. A version 2
 // store keeps it in the facts of the head revision. Older stores are active.
 query: cstring = "SELECT id, seq, ordinal, live, ownership, claim, 1 FROM heads WHERE id=?1"
 if layout.marker {
  query = "SELECT id, seq, ordinal, live, ownership, claim, active FROM heads WHERE id=?1"
 } else if layout.facts {
  query = "SELECT h.id, h.seq, h.ordinal, h.live, h.ownership, h.claim, a.active FROM heads h LEFT JOIN activation a ON a.id=h.id AND a.seq=h.seq WHERE h.id=?1"
 }
 stmt, err := sql_prepare(o.db, query)
 if err != .None { return {}, false, err }
 defer _ = sql_finish(stmt)
 err = sql_bind_text(stmt, 1, id)
 if err != .None { return {}, false, err }
 rc := sqlite3_step(stmt)
 if rc == SQLITE_DONE { return {}, false, .None }
 if rc != SQLITE_ROW { return {}, false, sql_error(rc) }
 buf: [MAX_ID_BYTES]u8
 n, read_err := sql_column_text(stmt, 0, buf[:])
 if read_err != .None || string(buf[:n]) != id { return {}, false, .Corrupt }
 for col in i32(1)..=i32(6) {
  if sqlite3_column_type(stmt, col) != SQLITE_INTEGER { return {}, false, .Corrupt }
 }
 seq := sqlite3_column_int64(stmt, 1)
 ordinal := sqlite3_column_int64(stmt, 2)
 live := sqlite3_column_int64(stmt, 3)
 ownership := sqlite3_column_int64(stmt, 4)
 claim := sqlite3_column_int64(stmt, 5)
 bit := sqlite3_column_int64(stmt, 6)
 if seq <= 0 || ordinal < 1 || ordinal > MAX_IDS || live < 0 || live > 1 || ownership < 0 || ownership > 1 || claim < 0 || claim > 1 || bit < 0 || bit > 1 { return {}, false, .Corrupt }
 if sqlite3_step(stmt) != SQLITE_DONE { return {}, false, .Corrupt }
 return Head{key = {authority = o.root.authority, id = id, sequence = seq}, ordinal = ordinal, live = live == 1, user_owned = ownership == 1, claimed = claim == 1, inactive = bit == 0}, true, .None
}
@(private)
sql_column_blob :: proc(stmt: rawptr, col: i32, out: []u8) -> (int, Error) {
 if sqlite3_column_type(stmt, col) != SQLITE_BLOB {return 0, .Corrupt}
 n := int(sqlite3_column_bytes(stmt, col))
 if n < 0 || n > MAX_ITEM_BYTES || n > len(out) {return 0, .Corrupt}
 if n > 0 { copy(out[:n], ([^]u8)(sqlite3_column_blob(stmt, col))[:n]) }
 return n, .None
}
@(private)
sql_finish :: proc(stmt: rawptr) -> Error { return sql_error(sqlite3_finalize(stmt)) }
// Execute a single fixed statement and surface finalization failures as well.
@(private)
sql_execute :: proc(db: rawptr, sql: cstring) -> Error {
 stmt, err := sql_prepare(db, sql)
 if err != .None { return err }
 rc := sqlite3_step(stmt)
 fin := sql_finish(stmt)
 // A row is not completion: accepting it would let transaction-control
 // callers treat an unfinished statement as a successful write.
 if rc == SQLITE_ROW { return .Write_Failed }
 if rc != SQLITE_DONE { return sql_error(rc) }
 return fin
}
@(private)
sql_close :: proc(db: rawptr) -> Error { return sql_error(sqlite3_close(db)) }
@(private)
sql_rollback :: proc(db: rawptr) -> Error {
 return sql_execute(db, "ROLLBACK")
}

// The activation extension. SQLite stores the added column after the last one.
@(private)
ACTIVATION_ADD_COLUMN :: "ALTER TABLE heads ADD COLUMN active INTEGER NOT NULL DEFAULT 1 CHECK(active IN (0,1))"
// Older executables reject any extra table.
@(private)
activation_marker_schema :: "CREATE TABLE activation_format (singleton INTEGER PRIMARY KEY CHECK(singleton=1), format INTEGER NOT NULL CHECK(format=1), authority BLOB NOT NULL CHECK(length(authority)=16)) STRICT"

// Fixed schema, one statement per entry for bounded prepared execution.
@(private)
catalog_schema := [6]cstring {
 "CREATE TABLE meta (singleton INTEGER PRIMARY KEY CHECK(singleton=1), authority BLOB NOT NULL CHECK(length(authority)=16), version INTEGER NOT NULL CHECK(version=1), high_water INTEGER NOT NULL CHECK(high_water>=0)) STRICT",
 "CREATE TABLE heads (id TEXT PRIMARY KEY, seq INTEGER NOT NULL CHECK(seq>0), ordinal INTEGER NOT NULL UNIQUE CHECK(ordinal BETWEEN 1 AND 4096), live INTEGER NOT NULL CHECK(live IN (0,1)), ownership INTEGER NOT NULL, claim INTEGER NOT NULL) STRICT",
 "CREATE TABLE history (id TEXT NOT NULL, seq INTEGER NOT NULL CHECK(seq>0), parent INTEGER, kind INTEGER NOT NULL, restore_seq INTEGER, commit_id INTEGER NOT NULL CHECK(commit_id>0), tag BLOB NOT NULL, digest BLOB NOT NULL, size INTEGER NOT NULL CHECK(size BETWEEN 0 AND 1048576), PRIMARY KEY(id,seq), FOREIGN KEY(id) REFERENCES heads(id)) STRICT",
 "CREATE TABLE content (id TEXT NOT NULL, seq INTEGER NOT NULL, bytes BLOB NOT NULL CHECK(length(bytes)<=1048576), PRIMARY KEY(id,seq), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT",
 "CREATE TABLE receipts (principal TEXT NOT NULL, request BLOB NOT NULL CHECK(length(request)=16), fingerprint BLOB NOT NULL CHECK(length(fingerprint)=32), reason TEXT NOT NULL, commit_id INTEGER NOT NULL UNIQUE CHECK(commit_id>0), PRIMARY KEY(principal,request)) STRICT",
 "CREATE TABLE receipt_items (commit_id INTEGER NOT NULL, position INTEGER NOT NULL CHECK(position BETWEEN 0 AND 7), id TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY(commit_id,position), UNIQUE(id,seq), FOREIGN KEY(commit_id) REFERENCES receipts(commit_id), FOREIGN KEY(id,seq) REFERENCES history(id,seq)) STRICT",
}

// Check the committed identity inside an already active transaction. A missing,
// malformed or duplicate metadata row cannot authorize this database.
@(private)
sql_check_authority :: proc(db: rawptr, expected: [16]u8) -> Error {
 stmt, err := sql_prepare(db, "SELECT authority, version, high_water FROM meta WHERE singleton=1")
 if err != .None { return .Corrupt }
 defer _ = sql_finish(stmt)
 if sqlite3_step(stmt) != SQLITE_ROW { return .Corrupt }
 actual: [16]u8
 n, read_err := sql_column_blob(stmt, 0, actual[:])
 if read_err != .None || n != 16 || actual != expected { return .Corrupt }
 // check_layout decides which objects each version requires.
 if sqlite3_column_type(stmt, 1) != SQLITE_INTEGER || sqlite3_column_int64(stmt, 1) < 1 || sqlite3_column_int64(stmt, 1) > AUDIT_VERSION { return .Corrupt }
 if sqlite3_column_type(stmt, 2) != SQLITE_INTEGER || sqlite3_column_int64(stmt, 2) < 0 { return .Corrupt }
 if sqlite3_step(stmt) != SQLITE_DONE { return .Corrupt }
 return .None
}

foreign sqlite {
 sqlite3_libversion_number :: proc "c" () -> i32 ---
 sqlite3_db_config :: proc "c" (db: rawptr, op: i32, #c_vararg args: ..any) -> i32 ---
}

@(private)
sql_scalar :: proc(db: rawptr, query: cstring, expected: i64) -> Error {
 stmt, err := sql_prepare(db, query)
 if err != .None { return .Corrupt }
 defer _ = sql_finish(stmt)
 if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER || sqlite3_column_int64(stmt, 0) != expected || sqlite3_step(stmt) != SQLITE_DONE { return .Corrupt }
 return .None
}

// The caller holds the writer lock and retains the validated candidate descriptor.
@(private)
sql_open_private :: proc(parent: i32, name: cstring, candidate: ^Candidate, authority: [16]u8, mode: Open_Mode, read_only := false) -> (rawptr, Error) {
 id, valid := validate_identity(parent, candidate.fd, name, false)
 if !valid || id != candidate.identity || sqlite3_libversion_number() < 3037000 { return nil, .Corrupt }
 db: rawptr
 open_result := sqlite3_open_v2(cstring(&candidate.path[0]), &db, SQLITE_OPEN_READONLY, nil) if read_only else sqlite3_open(cstring(&candidate.path[0]), &db)
 if open_result != SQLITE_OK {
  if db != nil { _ = sql_close(db) }
  return nil, .Write_Failed
 }
 success := false
 defer if !success { _ = sql_close(db) }
 id_after, still_valid := validate_identity(parent, candidate.fd, name, false)
 if !still_valid || id_after != id { return nil, .Corrupt }
 if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
  extension: i32
  if sqlite3_db_config(db, SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION, i32(0), &extension) != SQLITE_OK || extension != 0 { return nil, .Write_Failed }
 }
 defensive: i32
 if sqlite3_db_config(db, SQLITE_DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK || defensive != 1 { return nil, .Write_Failed }
 _ = sqlite3_limit(db, SQLITE_LIMIT_LENGTH, 2*1024*1024)
 if sqlite3_limit(db, SQLITE_LIMIT_LENGTH, -1) != 2*1024*1024 { return nil, .Write_Failed }
 settings := [4]cstring{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON"}
 for setting in settings {
  if sql_execute(db, setting) != .None { return nil, .Write_Failed }
 }
 checks := [4]cstring{"PRAGMA foreign_keys", "PRAGMA trusted_schema", "PRAGMA synchronous", "PRAGMA fullfsync"}
 for check in checks {
  expected: i64 = 1
  if check == "PRAGMA trusted_schema" { expected = 0 }
  if check == "PRAGMA synchronous" { expected = 2 }
  if sql_scalar(db, check, expected) != .None { return nil, .Corrupt }
 }
 if sql_scalar(db, "PRAGMA busy_timeout=0", 0) != .None { return nil, .Write_Failed }
 begin: cstring = "BEGIN" if read_only else "BEGIN IMMEDIATE"
 if sql_execute(db, begin) != .None { return nil, .Busy }
 committed := false
 defer if !committed { _ = sql_rollback(db) }
 if mode == .Init {
  for statement in catalog_schema {
   if sql_execute(db, statement) != .None { return nil, .Write_Failed }
  }
  stmt, err := sql_prepare(db, "INSERT INTO meta VALUES(1,?,1,0)")
  if err != .None { return nil, err }
  authority_copy := authority
  bind_err := sql_bind_blob(stmt, 1, authority_copy[:])
  rc := sqlite3_step(stmt)
  fin := sql_finish(stmt)
  if bind_err != .None || rc != SQLITE_DONE || fin != .None { return nil, .Write_Failed }
  if sql_execute(db, "PRAGMA application_id=1313819467") != .None { return nil, .Write_Failed }
 }
 if sql_scalar(db, "PRAGMA application_id", 1313819467) != .None || sql_check_authority(db, authority) != .None { return nil, .Corrupt }
 if check_layout(db, authority) != .None { return nil, .Corrupt }
 if sql_scalar(db, "SELECT CASE WHEN high_water=(SELECT count(*) FROM receipts) AND high_water=coalesce((SELECT max(commit_id) FROM receipts),0) THEN 1 ELSE 0 END FROM meta WHERE singleton=1", 1) != .None { return nil, .Corrupt }
 if sql_execute(db, "COMMIT") != .None { return nil, .Write_Failed }
 committed = true
 if mode == .Init { _ = durability_fault("schema-committed-v1") }
 success = true
 return db, .None
}

@(private)
Catalog_Limits :: struct { high_water, history_count, max_ordinal, id_count: i64 }

// Called inside the writer transaction before any candidate rows are written.
@(private)
load_limits :: proc(db: rawptr, history_needed, ids_needed: i64) -> (Catalog_Limits, Error) {
 if db == nil || history_needed < 0 || ids_needed < 0 { return {}, .Invalid_Input }
 stmt, err := sql_prepare(db, "SELECT high_water, (SELECT count(*) FROM history), (SELECT coalesce(max(ordinal),0) FROM heads), (SELECT count(*) FROM heads) FROM meta WHERE singleton=1")
 if err != .None { return {}, err }
 defer _ = sql_finish(stmt)
 rc := sqlite3_step(stmt)
 if rc != SQLITE_ROW { if rc == SQLITE_DONE { return {}, .Corrupt }; return {}, sql_error(rc) }
 for col in i32(0)..=i32(3) { if sqlite3_column_type(stmt, col) != SQLITE_INTEGER { return {}, .Corrupt } }
 limits := Catalog_Limits{sqlite3_column_int64(stmt, 0), sqlite3_column_int64(stmt, 1), sqlite3_column_int64(stmt, 2), sqlite3_column_int64(stmt, 3)}
 rc = sqlite3_step(stmt)
 if rc != SQLITE_DONE { if rc == SQLITE_ROW { return {}, .Corrupt }; return {}, sql_error(rc) }
 if limits.high_water < 0 || limits.history_count < 0 || limits.history_count > MAX_HISTORY || limits.id_count < 0 || limits.id_count > MAX_IDS || limits.max_ordinal < limits.id_count || limits.max_ordinal > MAX_IDS{ return {}, .Corrupt }
 if limits.high_water == max(i64) || history_needed > MAX_HISTORY - limits.history_count || ids_needed > MAX_IDS - limits.id_count || ids_needed > MAX_IDS - limits.max_ordinal { return {}, .Full }
 return limits, .None
}

foreign sqlite { sqlite3_changes :: proc "c" (db: rawptr) -> i32 --- }

// Caller owns the transaction and decides whether to commit or roll back.
@(private)
advance_commit :: proc(db: rawptr, expected: i64) -> Error {
 if db == nil || expected < 0 { return .Invalid_Input }
 if expected == max(i64) { return .Full }
 stmt, err := sql_prepare(db, "UPDATE meta SET high_water=?1 WHERE singleton=1 AND high_water=?2")
 if err != .None { return err }
 err = sql_error(sqlite3_bind_int64(stmt, 1, expected + 1))
 if err == .None { err = sql_error(sqlite3_bind_int64(stmt, 2, expected)) }
 if err != .None { _ = sql_finish(stmt); return err }
 rc := sqlite3_step(stmt)
 changed := sqlite3_changes(db)
 fin := sql_finish(stmt)
 if rc != SQLITE_DONE { if rc == SQLITE_ROW { return .Write_Failed }; return sql_error(rc) }
 if fin != .None { return fin }
 if changed != 1 { return .Conflict }
 return .None
}
