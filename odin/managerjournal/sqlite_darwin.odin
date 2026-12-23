#+build darwin
package managerjournal

// Private SQLite primitives over Hako's pinned amalgamation archive. The
// system library is never linked. Every column is copied before the statement
// steps or finalizes.

import "core:strings"

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
@(default_calling_convention = "c")
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc(name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc(db: rawptr) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc(stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc(stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc(stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc(stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc(stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc(stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_text :: proc(stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_blob :: proc(stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc(stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc(stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc(db: rawptr) -> i32 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_BUSY :: 5
@(private)
SQLITE_LOCKED :: 6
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
SQLITE_NULL :: 5
@(private)
SQLITE_OPEN_READWRITE :: 0x2

@(private)
Arg :: union {
	i64,
	string,
	[]u8,
}

// SQLITE_TRANSIENT copies the bytes before the bind returns.
@(private)
prepare :: proc(db: rawptr, sql: cstring, args: []Arg) -> (stmt: rawptr, ok: bool) {
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK { return nil, false }
	empty: u8
	transient := rawptr(~uintptr(0))
	for arg, i in args {
		index := i32(i + 1)
		rc: i32 = -1
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, index, v)
		case string:
			data := rawptr(raw_data(v)) if len(v) > 0 else rawptr(&empty)
			rc = sqlite3_bind_text(stmt, index, data, i32(len(v)), transient)
		case []u8:
			data := rawptr(raw_data(v)) if len(v) > 0 else rawptr(&empty)
			rc = sqlite3_bind_blob(stmt, index, data, i32(len(v)), transient)
		}
		if rc != SQLITE_OK {
			_ = sqlite3_finalize(stmt)
			return nil, false
		}
	}
	return stmt, true
}

// Run one statement that returns no row and changes exactly `want` rows. A
// negative want skips the count.
@(private)
execute_sql :: proc(db: rawptr, sql: cstring, args: []Arg = nil, want: i32 = -1) -> bool {
	stmt, ok := prepare(db, sql, args)
	if !ok { return false }
	rc := sqlite3_step(stmt)
	// A pragma may answer with one row.
	for rc == SQLITE_ROW {
		rc = sqlite3_step(stmt)
	}
	changed := sqlite3_changes(db)
	fin := sqlite3_finalize(stmt)
	return rc == SQLITE_DONE && fin == SQLITE_OK && (want < 0 || changed == want)
}

// One integer of the first row. False on any error or a non-integer column.
@(private)
query_int :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> (value: i64, ok: bool) {
	stmt, prepared := prepare(db, sql, args)
	if !prepared { return 0, false }
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW || sqlite3_column_type(stmt, 0) != SQLITE_INTEGER { return 0, false }
	return sqlite3_column_int64(stmt, 0), true
}

@(private)
column_bytes :: proc(stmt: rawptr, col: i32, kind: i32) -> ([]u8, bool) {
	if sqlite3_column_type(stmt, col) != kind { return nil, false }
	data := sqlite3_column_text(stmt, col) if kind == SQLITE_TEXT else sqlite3_column_blob(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if n < 0 || (n > 0 && data == nil) { return nil, false }
	if n == 0 { return nil, true }
	return ([^]u8)(data)[:n], true
}

// Copy a bounded TEXT column. An SQL NULL yields present=false.
@(private)
column_string :: proc(stmt: rawptr, col: i32, limit: int, allocator := context.allocator) -> (value: string, present: bool, ok: bool) {
	if sqlite3_column_type(stmt, col) == SQLITE_NULL { return "", false, true }
	bytes, good := column_bytes(stmt, col, SQLITE_TEXT)
	if !good || len(bytes) > limit { return "", false, false }
	copied, err := strings.clone(string(bytes), allocator)
	if err != nil { return "", false, false }
	return copied, true, true
}
