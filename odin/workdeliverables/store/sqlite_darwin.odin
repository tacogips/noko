#+build darwin
package workdeliverables_store

// Private SQLite primitives over Hako's pinned archive built by the locked
// mise task build:hako-sqlite. No system SQLite and no extension loading.
// Every statement is prepared with bound values and finalized on every exit.
// Nothing here is visible outside the package.

import wd ".."

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"

@(private)
foreign sqlite {
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	sqlite3_limit :: proc "c" (db: rawptr, id, value: i32) -> i32 ---
	sqlite3_compileoption_used :: proc "c" (option: cstring) -> i32 ---
	sqlite3_libversion_number :: proc "c" () -> i32 ---
	sqlite3_db_config :: proc "c" (db: rawptr, op: i32, #c_vararg args: ..any) -> i32 ---
}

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
SQLITE_TOOBIG :: 18
@(private)
SQLITE_CONSTRAINT :: 19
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
SQLITE_OPEN_READONLY :: 0x1
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION :: 1005
@(private)
SQLITE_DBCONFIG_DEFENSIVE :: 1010
@(private)
SQLITE_LIMIT_LENGTH :: 0

@(private)
SQL_LENGTH_LIMIT :: 1 << 20

@(private)
rc_reason :: proc(rc: i32) -> wd.Reason {
	switch rc & SQLITE_PRIMARY_MASK {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE: return .None
	case SQLITE_BUSY, SQLITE_LOCKED: return .Busy
	case SQLITE_FULL, SQLITE_TOOBIG: return .Limit
	case SQLITE_NOMEM: return .Out_Of_Memory
	case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_CONSTRAINT: return .Corrupt
	}
	return .IO
}

@(private)
prepare :: proc(db: rawptr, sql: cstring) -> (rawptr, wd.Reason) {
	stmt: rawptr
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK {
		if stmt != nil {_ = sqlite3_finalize(stmt)}
		return nil, rc_reason(rc)
	}
	return stmt, .None
}

@(private)
finish :: proc(stmt: rawptr) {
	if stmt != nil {_ = sqlite3_finalize(stmt)}
}

@(private)
bind_int :: proc(stmt: rawptr, index: i32, value: u64) -> wd.Reason {
	if value > u64(max(i64)) {return .Limit}
	return rc_reason(sqlite3_bind_int64(stmt, index, i64(value)))
}

@(private)
bind_text :: proc(stmt: rawptr, index: i32, value: string) -> wd.Reason {
	if len(value) < 1 || len(value) > 128 {return .Invalid}
	// SQLITE_TRANSIENT copies the bytes before the call returns.
	return rc_reason(sqlite3_bind_text(stmt, index, raw_data(value), i32(len(value)), rawptr(~uintptr(0))))
}

@(private)
bind_bytes :: proc(stmt: rawptr, index: i32, value: []u8) -> wd.Reason {
	if len(value) > wd.MAX_META {return .Limit}
	empty: u8
	data := raw_data(value)
	if len(value) == 0 {data = &empty}
	return rc_reason(sqlite3_bind_blob(stmt, index, data, i32(len(value)), rawptr(~uintptr(0))))
}

@(private)
exec :: proc(db: rawptr, sql: cstring) -> wd.Reason {
	stmt, err := prepare(db, sql)
	if err != .None {return err}
	defer finish(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {return .None}
		if rc != SQLITE_ROW {return rc_reason(rc)}
	}
}

@(private)
col_int :: proc(stmt: rawptr, col: i32) -> (i64, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {return 0, false}
	return sqlite3_column_int64(stmt, col), true
}

@(private)
scalar :: proc(db: rawptr, sql: cstring) -> (i64, wd.Reason) {
	stmt, err := prepare(db, sql)
	if err != .None {return 0, err}
	defer finish(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		if rc == SQLITE_DONE {return 0, .Corrupt}
		return 0, rc_reason(rc)
	}
	v, ok := col_int(stmt, 0)
	if !ok || sqlite3_step(stmt) != SQLITE_DONE {return 0, .Corrupt}
	return v, .None
}

@(private)
col_text :: proc(stmt: rawptr, col: i32, max_len: int) -> (string, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {return "", false}
	n := int(sqlite3_column_bytes(stmt, col))
	data := sqlite3_column_text(stmt, col)
	if n < 0 || n > max_len || data == nil {return "", false}
	return string(([^]u8)(data)[:n]), true
}

// Borrow the blob bytes of the current row until the next step.
@(private)
col_blob :: proc(stmt: rawptr, col: i32, max_len: int) -> ([]u8, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_BLOB {return nil, false}
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > max_len {return nil, false}
	if n == 0 {return nil, true}
	data := sqlite3_column_blob(stmt, col)
	if data == nil {return nil, false}
	return ([^]u8)(data)[:n], true
}
