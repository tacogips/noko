#+build darwin
package recordsowner

import "base:runtime"

// Private SQLite primitives over Hako's pinned archive built by the locked
// mise task build:hako-sqlite. No system SQLite, no extension loading. Every
// statement is prepared with bound values and finalized on every exit.

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign import libc "system:c"

@(private)
foreign sqlite {
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	sqlite3_bind_null :: proc "c" (stmt: rawptr, index: i32) -> i32 ---
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_limit :: proc "c" (db: rawptr, id, value: i32) -> i32 ---
	sqlite3_compileoption_used :: proc "c" (option: cstring) -> i32 ---
	sqlite3_libversion_number :: proc "c" () -> i32 ---
	sqlite3_db_config :: proc "c" (db: rawptr, op: i32, #c_vararg args: ..any) -> i32 ---
	sqlite3_progress_handler :: proc "c" (db: rawptr, count: i32, callback: proc "c" (rawptr) -> i32, arg: rawptr) ---
}

@(private)
foreign libc {
	@(link_name = "flock")
	c_flock :: proc "c" (fd: i32, operation: i32) -> i32 ---
	@(link_name = "usleep")
	c_usleep :: proc "c" (us: u32) -> i32 ---
	@(link_name = "realpath")
	c_realpath :: proc "c" (path: cstring, resolved: [^]u8) -> cstring ---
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
SQLITE_INTERRUPT :: 9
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
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION :: 1005
@(private)
SQLITE_DBCONFIG_DEFENSIVE :: 1010
@(private)
SQLITE_LIMIT_LENGTH :: 0

// Longest value, SQL text or row the connection will materialize. A stored
// record is bounded by records.MAX_JSON plus a key and two timestamps.
@(private)
SQL_LENGTH_LIMIT :: 1 << 21

@(private)
LOCK_EX_NB :: 2 | 4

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

// Work and cancellation bound shared by every statement of one call.
@(private)
Guard :: struct {
	cancel:  ^Cancel,
	calls:   int,
	failure: Error,
}

@(private)
sql_progress :: proc "c" (arg: rawptr) -> i32 {
	context = runtime.default_context()
	g := (^Guard)(arg)
	if polled(g.cancel) {
		g.failure = .Cancelled
		return 1
	}
	g.calls += 1
	if g.calls > MAX_SQL_CALLS {
		g.failure = .Work_Limit
		return 1
	}
	return 0
}

// The error of a failed step, preferring the reason the guard interrupted.
@(private)
step_error :: proc(g: ^Guard, rc: i32) -> Error {
	if rc & SQLITE_PRIMARY_MASK == SQLITE_INTERRUPT {
		return g.failure if g.failure != .None else .Io
	}
	return rc_error(rc)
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
bind_null :: proc(stmt: rawptr, index: i32) -> Error {
	return rc_error(sqlite3_bind_null(stmt, index))
}

// Bind bytes as given. A non-nil pointer keeps empty bytes distinct from NULL.
// SQLITE_TRANSIENT copies the bytes before the call returns.
@(private)
bind_bytes :: proc(stmt: rawptr, index: i32, value: string) -> Error {
	if len(value) > int(max(i32)) {
		return .Invalid
	}
	empty: u8
	data := rawptr(raw_data(value))
	if len(value) == 0 {
		data = &empty
	}
	return rc_error(sqlite3_bind_blob(stmt, index, data, i32(len(value)), rawptr(~uintptr(0))))
}

@(private)
bind_text :: proc(stmt: rawptr, index: i32, value: string) -> Error {
	if len(value) < 1 || len(value) > MAX_STAMP * 2 {
		return .Invalid
	}
	return rc_error(sqlite3_bind_text(stmt, index, raw_data(value), i32(len(value)), rawptr(~uintptr(0))))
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

// One write statement must finish with DONE and no row.
@(private)
step_done :: proc(g: ^Guard, stmt: rawptr) -> Error {
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {
		return .None
	}
	e := step_error(g, rc)
	return e if e != .None else .Io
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

@(private)
col_int :: proc(stmt: rawptr, col: i32) -> (i64, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {
		return 0, false
	}
	return sqlite3_column_int64(stmt, col), true
}

// Borrow the blob bytes of the current row until the next step. The length is
// checked before the bytes are touched.
@(private)
col_view :: proc(stmt: rawptr, col: i32, max_len: int) -> (view: []u8, ok: bool) {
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

// Borrow bounded text of the current row until the next step.
@(private)
col_str :: proc(stmt: rawptr, col: i32, max_len: int) -> (s: string, ok: bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {
		return "", false
	}
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || n > max_len {
		return "", false
	}
	if n == 0 {
		return "", true
	}
	data := sqlite3_column_text(stmt, col)
	if data == nil {
		return "", false
	}
	return string(([^]u8)(data)[:n]), true
}

@(private)
sleep_ms :: proc(ms: int) {
	_ = c_usleep(u32(ms * 1000))
}
