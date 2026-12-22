package placementstore

// Private SQLite primitives for the placement store. The archive is Hako's
// pinned SQLite amalgamation, produced by the locked mise task
// build:hako-sqlite, the same one odin/catalog links. Handles never leave the
// package. A statement is always finalized by its caller on every exit.

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	sqlite3_limit :: proc "c" (db: rawptr, id, value: i32) -> i32 ---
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
SQLITE_READONLY :: 8
@(private)
SQLITE_CORRUPT :: 11
@(private)
SQLITE_FULL :: 13
@(private)
SQLITE_CANTOPEN :: 14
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
SQLITE_BLOB :: 4
@(private)
SQLITE_OPEN_READONLY :: 0x1
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_OPEN_CREATE :: 0x4
@(private)
SQLITE_LIMIT_LENGTH :: 0

@(private)
sql_error :: proc(rc: i32) -> Error {
	switch rc & SQLITE_PRIMARY_MASK {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE:
		return .None
	case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_READONLY:
		return .Busy
	case SQLITE_FULL:
		return .Full
	case SQLITE_NOMEM:
		return .Out_Of_Memory
	case SQLITE_CORRUPT, SQLITE_NOTADB:
		return .Corrupt
	case SQLITE_CANTOPEN:
		return .Missing
	case:
		return .Write_Failed
	}
}

@(private)
prep :: proc(db: rawptr, sql: cstring) -> (rawptr, Error) {
	stmt: rawptr
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	return stmt, sql_error(rc)
}

// Runs one statement that returns no rows.
@(private)
run :: proc(db: rawptr, sql: cstring) -> Error {
	stmt, err := prep(db, sql)
	if err != .None {return err}
	rc := sqlite3_step(stmt)
	_ = sqlite3_finalize(stmt)
	if rc != SQLITE_DONE && rc != SQLITE_ROW {return sql_error(rc)}
	return .None
}

@(private)
bind_i64 :: proc(stmt: rawptr, index: i32, v: i64) -> Error {
	return sql_error(sqlite3_bind_int64(stmt, index, v))
}

@(private)
bind_blob :: proc(stmt: rawptr, index: i32, v: []u8) -> Error {
	if len(v) > 8192 {return .Invalid}
	// A non-nil pointer keeps an empty blob distinct from NULL. SQLITE_TRANSIENT copies.
	empty: u8
	data := raw_data(v)
	if len(v) == 0 {data = &empty}
	return sql_error(sqlite3_bind_blob(stmt, index, data, i32(len(v)), rawptr(uintptr(max(uint)))))
}

@(private)
col_i64 :: proc(stmt: rawptr, col: i32) -> (i64, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {return 0, false}
	return sqlite3_column_int64(stmt, col), true
}

@(private)
col_blob :: proc(stmt: rawptr, col: i32, out: []u8) -> (int, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_BLOB {return 0, false}
	n := int(sqlite3_column_bytes(stmt, col))
	data := sqlite3_column_blob(stmt, col)
	if n < 0 || n > len(out) {return 0, false}
	if n > 0 {
		if data == nil {return 0, false}
		copy(out[:n], ([^]u8)(data)[:n])
	}
	return n, true
}
