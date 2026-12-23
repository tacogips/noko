#+build darwin
package websettings_local

// Private statements over Hako's pinned SQLite archive, produced by the locked
// mise task build:hako-sqlite. The system library is never linked.

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_null :: proc "c" (stmt: rawptr, index: i32) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_BUSY :: 5
@(private)
SQLITE_LOCKED :: 6
@(private)
SQLITE_CORRUPT :: 11
@(private)
SQLITE_NOTADB :: 26
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_INTEGER :: 1
@(private)
SQLITE_BLOB :: 4
@(private)
SQLITE_NULL :: 5
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_OPEN_NOFOLLOW :: 0x01000000

// A nil Arg binds SQL NULL.
@(private)
Arg :: union {
	i64,
	[]u8,
}

@(private)
sql_status :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE:
		return .None
	case SQLITE_BUSY, SQLITE_LOCKED:
		return .Busy
	case SQLITE_CORRUPT, SQLITE_NOTADB:
		return .Corrupt
	}
	return .Unavailable
}

@(private)
sql_prepare :: proc(db: rawptr, sql: cstring, args: []Arg) -> (stmt: rawptr, err: Error) {
	if rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil); rc != SQLITE_OK {
		return nil, sql_status(rc)
	}
	for a, i in args {
		rc: i32
		switch v in a {
		case i64:
			rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		case []u8:
			// SQLITE_TRANSIENT copies the bytes before returning.
			rc = sqlite3_bind_blob(stmt, i32(i + 1), raw_data(v), i32(len(v)), rawptr(uintptr(max(uint))))
		case nil:
			rc = sqlite3_bind_null(stmt, i32(i + 1))
		}
		if rc != SQLITE_OK {
			_ = sqlite3_finalize(stmt)
			return nil, sql_status(rc)
		}
	}
	return stmt, .None
}

// One statement that must complete without a row.
@(private)
sql_run :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> Error {
	stmt, err := sql_prepare(db, sql, args)
	if err != .None {return err}
	rc := sqlite3_step(stmt)
	fin := sqlite3_finalize(stmt)
	if rc != SQLITE_DONE {
		return rc == SQLITE_ROW ? Error.Corrupt : sql_status(rc)
	}
	return sql_status(fin)
}

// One write that must change exactly one row.
@(private)
sql_write_one :: proc(db: rawptr, sql: cstring, args: []Arg) -> Error {
	if err := sql_run(db, sql, args); err != .None {return err}
	return sqlite3_changes(db) == 1 ? Error.None : Error.Corrupt
}

@(private)
sql_scalar :: proc(db: rawptr, sql: cstring) -> (value: i64, err: Error) {
	stmt := sql_prepare(db, sql, nil) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		return 0, rc == SQLITE_DONE ? Error.Corrupt : sql_status(rc)
	}
	if sqlite3_column_type(stmt, 0) != SQLITE_INTEGER {return 0, .Corrupt}
	return sqlite3_column_int64(stmt, 0), .None
}

// A blob of at most len(out) bytes. NULL reads as empty only when allowed.
@(private)
column_blob :: proc(stmt: rawptr, col: i32, out: []u8, nullable := false) -> (n: int, ok: bool) {
	kind := sqlite3_column_type(stmt, col)
	if kind == SQLITE_NULL {return 0, nullable}
	if kind != SQLITE_BLOB {return 0, false}
	size := int(sqlite3_column_bytes(stmt, col))
	if size <= 0 || size > len(out) {return 0, false}
	data := sqlite3_column_blob(stmt, col)
	if data == nil {return 0, false}
	copy(out, ([^]u8)(data)[:size])
	return size, true
}

// A non-negative integer no larger than limit.
@(private)
column_number :: proc(stmt: rawptr, col: i32, limit: i64 = max(i64)) -> (i64, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {return 0, false}
	v := sqlite3_column_int64(stmt, col)
	if v < 0 || v > limit {return 0, false}
	return v, true
}

@(private)
column_optional :: proc(stmt: rawptr, col: i32) -> (value: i64, present: bool, ok: bool) {
	if sqlite3_column_type(stmt, col) == SQLITE_NULL {return 0, false, true}
	value, ok = column_number(stmt, col)
	return value, ok, ok
}
