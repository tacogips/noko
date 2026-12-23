#+build darwin
package memorystore

// Private SQLite primitives over Hako's pinned archive built by the locked
// mise task build:hako-sqlite. No system SQLite, no extension loading. Every
// statement is prepared with bound values and finalized on every exit.
// Nothing here is visible outside the package.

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
	sqlite3_reset :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_changes ::proc "c" (db: rawptr) -> i32 ---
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
SQLITE_OPEN_READONLY :: 0x1
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION :: 1005
@(private)
SQLITE_DBCONFIG_DEFENSIVE :: 1010
@(private)
SQLITE_LIMIT_LENGTH :: 0

// Longest value, SQL text or row the connection will materialize.
@(private)
SQL_LENGTH_LIMIT :: 1 << 20

@(private)
rc_error :: proc(rc: i32) -> Error {
	switch rc & SQLITE_PRIMARY_MASK {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE:
		return .None
	case SQLITE_BUSY, SQLITE_LOCKED:
		return .Busy
	case SQLITE_FULL, SQLITE_NOMEM, SQLITE_TOOBIG:
		return .Resource
	case SQLITE_CORRUPT, SQLITE_NOTADB:
		return .Corrupt
	case:
		return .Io
	}
}

@(private)
prepare :: proc(db: rawptr, sql: cstring) -> (rawptr, Error) {
	stmt: rawptr
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK {
		if stmt != nil {
			_ = sqlite3_finalize(stmt)
		}
		return nil, rc_error(rc)
	}
	return stmt, .None
}

@(private)
finish :: proc(stmt: rawptr) {
	if stmt != nil {
		_ = sqlite3_finalize(stmt)
	}
}

@(private)
bind_int :: proc(stmt: rawptr, index: i32, value: u64) -> Error {
	if value > u64(max(i64)) {
		return .Invalid
	}
	return rc_error(sqlite3_bind_int64(stmt, index, i64(value)))
}

@(private)
bind_text :: proc(stmt: rawptr, index: i32, value: string) -> Error {
	if len(value) < 1 || len(value) > 128 {
		return .Invalid
	}
	// SQLITE_TRANSIENT copies the bytes before the call returns.
	return rc_error(sqlite3_bind_text(stmt, index, raw_data(value), i32(len(value)), rawptr(~uintptr(0))))
}

@(private)
bind_bytes :: proc(stmt: rawptr, index: i32, value: []u8) -> Error {
	if len(value) > 65536 {
		return .Invalid
	}
	// A non-nil pointer keeps empty bytes distinct from SQL NULL.
	empty: u8
	data := raw_data(value)
	if len(value) == 0 {
		data = &empty
	}
	return rc_error(sqlite3_bind_blob(stmt, index, data, i32(len(value)), rawptr(~uintptr(0))))
}

// Execute one fixed statement, draining any rows.
@(private)
exec :: proc(db: rawptr, sql: cstring) -> Error {
	stmt, err := prepare(db, sql)
	if err != .None {
		return err
	}
	defer finish(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			return .None
		}
		if rc != SQLITE_ROW {
			return rc_error(rc)
		}
	}
}

// One integer from a fixed query that returns exactly one row.
@(private)
scalar :: proc(db: rawptr, sql: cstring) -> (i64, Error) {
	stmt, err := prepare(db, sql)
	if err != .None {
		return 0, err
	}
	defer finish(stmt)
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		if rc == SQLITE_DONE {
			return 0, .Corrupt
		}
		return 0, rc_error(rc)
	}
	v, ok := col_int(stmt, 0)
	if !ok || sqlite3_step(stmt) != SQLITE_DONE {
		return 0, .Corrupt
	}
	return v, .None
}

// Count of master rows equal to the object by kind, name, owning table and
// byte-exact SQL text.
@(private)
count_object :: proc(db: rawptr, object: Object) -> (i64, Error) {
	stmt, err := prepare(db, "SELECT count(*) FROM sqlite_master WHERE type=?1 AND name=?2 AND tbl_name=?3 AND sql=?4")
	if err != .None {
		return 0, err
	}
	defer finish(stmt)
	parts := [4]cstring{object.kind, object.name, object.table, object.sql}
	for part, i in parts {
		text := string(part)
		if rc_error(sqlite3_bind_text(stmt, i32(i + 1), raw_data(text), i32(len(text)), rawptr(~uintptr(0)))) != .None {
			return 0, .Io
		}
	}
	rc := sqlite3_step(stmt)
	if rc != SQLITE_ROW {
		if rc == SQLITE_DONE {
			return 0, .Corrupt
		}
		return 0, rc_error(rc)
	}
	v, ok := col_int(stmt, 0)
	if !ok || sqlite3_step(stmt) != SQLITE_DONE {
		return 0, .Corrupt
	}
	return v, .None
}

@(private)
col_int :: proc(stmt: rawptr, col: i32) -> (i64, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {
		return 0, false
	}
	return sqlite3_column_int64(stmt, col), true
}

// Copy a bounded valid name into buf before the statement steps again.
@(private)
col_name :: proc(stmt: rawptr, col: i32, buf: ^[128]u8) -> (string, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {
		return "", false
	}
	n := int(sqlite3_column_bytes(stmt, col))
	data := sqlite3_column_text(stmt, col)
	if n < 1 || n > 128 || data == nil {
		return "", false
	}
	copy(buf[:n], ([^]u8)(data)[:n])
	return string(buf[:n]), true
}

// Borrow the blob bytes of the current row until the next step. The length is
// checked before any use.
@(private)
col_blob_view :: proc(stmt: rawptr, col: i32, max_len: int) -> ([]u8, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_BLOB {
		return nil, false
	}
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > max_len {
		return nil, false
	}
	if n == 0 {
		return nil, true
	}
	data := sqlite3_column_blob(stmt, col)
	if data == nil {
		return nil, false
	}
	return ([^]u8)(data)[:n], true
}
