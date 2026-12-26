#+build darwin
package devicelocal

// Private SQLite primitives over Hako's pinned archive built by the locked
// mise task build:hako-sqlite. No system SQLite and no extension loading.
// Every statement binds its values and is finalized on every exit.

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
	sqlite3_db_config :: proc "c" (db: rawptr, op: i32, #c_vararg args: ..any) -> i32 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_INTEGER :: 1
@(private)
SQLITE_TEXT :: 3
@(private)
SQLITE_BLOB :: 4
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_OPEN_NOFOLLOW :: 0x01000000
@(private)
SQLITE_DBCONFIG_ENABLE_LOAD_EXTENSION :: 1005
@(private)
SQLITE_DBCONFIG_DEFENSIVE :: 1010
@(private)
SQLITE_LIMIT_LENGTH :: 0
@(private)
SQL_LENGTH_LIMIT :: 1 << 16
@(private)
BUSY_TIMEOUT_MS :: 2000

// A bound value. SQLite copies text and blobs before the bind call returns.
@(private)
Blob :: distinct []u8
@(private)
Value :: union {
	i64,
	string,
	Blob,
}

@(private)
prepare :: proc(db: rawptr, sql: cstring, values: []Value) -> (stmt: rawptr, ok: bool) {
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
		finish(stmt)
		return nil, false
	}
	transient := rawptr(~uintptr(0))
	for value, i in values {
		index := i32(i + 1)
		code: i32 = SQLITE_OK
		switch v in value {
		case i64: code = sqlite3_bind_int64(stmt, index, v)
		case string: code = sqlite3_bind_text(stmt, index, raw_data(v), i32(len(v)), transient)
		case Blob: code = sqlite3_bind_blob(stmt, index, raw_data(v), i32(len(v)), transient)
		}
		if code != SQLITE_OK {
			finish(stmt)
			return nil, false
		}
	}
	return stmt, true
}

when ODIN_TEST {
	foreign sqlite {
		@(private)
		sqlite3_stmt_status :: proc "c" (stmt: rawptr, op, reset: i32) -> i32 ---
	}
	// Virtual machine steps of every statement this thread finished: what the
	// store visits. No product build has it.
	@(private, thread_local)
	vm_steps: int
}

@(private)
finish :: proc(stmt: rawptr) {
	if stmt == nil {return}
	// SQLITE_STMTSTATUS_VM_STEP
	when ODIN_TEST {vm_steps += int(sqlite3_stmt_status(stmt, 4, 0))}
	_ = sqlite3_finalize(stmt)
}

// Run one statement to completion, draining any rows.
@(private)
exec :: proc(db: rawptr, sql: cstring, values: ..Value) -> bool {
	stmt, ok := prepare(db, sql, values)
	if !ok {return false}
	defer finish(stmt)
	for {
		switch sqlite3_step(stmt) {
		case SQLITE_DONE: return true
		case SQLITE_ROW:
		case: return false
		}
	}
}

// One integer from a query that returns exactly one row.
@(private)
scalar :: proc(db: rawptr, sql: cstring, values: ..Value) -> (value: i64, ok: bool) {
	stmt := prepare(db, sql, values) or_return
	defer finish(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {return 0, false}
	value = column_int(stmt, 0) or_return
	return value, sqlite3_step(stmt) == SQLITE_DONE
}

@(private)
column_int :: proc(stmt: rawptr, col: i32) -> (i64, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {return 0, false}
	return sqlite3_column_int64(stmt, col), true
}

// Copy a text or blob column into out. The length is checked first.
@(private)
column_copy :: proc(stmt: rawptr, col: i32, kind: i32, out: []u8) -> (n: int, ok: bool) {
	if sqlite3_column_type(stmt, col) != kind {return 0, false}
	length := int(sqlite3_column_bytes(stmt, col))
	if length < 0 || length > len(out) {return 0, false}
	if length == 0 {return 0, true}
	data := sqlite3_column_blob(stmt, col) if kind == SQLITE_BLOB else sqlite3_column_text(stmt, col)
	if data == nil {return 0, false}
	return copy(out, ([^]u8)(data)[:length]), true
}
