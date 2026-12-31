package delegatestore

// Bound statements over Hako's pinned amalgamation archive, in the style of
// odin/specialisthost.

import "core:strings"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_file_control :: proc "c" (db: rawptr, name: cstring, op: i32, argument: rawptr) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_close_v2 :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

@(private) SQLITE_OK :: 0
@(private) SQLITE_BUSY :: 5
@(private) SQLITE_ROW :: 100
@(private) SQLITE_DONE :: 101
@(private) OPEN_READWRITE :: i32(0x2)
@(private) OPEN_FULLMUTEX :: i32(0x10000)
@(private) OPEN_NOFOLLOW :: i32(0x01000000)

@(private)
Value :: union {
	i64,
	string,
	[]u8,
}

// A nil pointer would bind NULL, so empty values point at a static byte.
@(private)
EMPTY := [1]u8{0}

@(private)
prepare :: proc(db: rawptr, sql: cstring, args: []Value) -> (stmt: rawptr, status: Status) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK {
		if stmt != nil {_ = sqlite3_finalize(stmt)}
		return nil, rc == SQLITE_BUSY ? .Busy : .Io
	}
	transient := rawptr(~uintptr(0))
	for arg, i in args {
		index := i32(i + 1)
		bound: i32
		switch v in arg {
		case i64:
			bound = sqlite3_bind_int64(stmt, index, v)
		case string:
			data := rawptr(raw_data(v)) if len(v) > 0 else rawptr(&EMPTY[0])
			bound = sqlite3_bind_text(stmt, index, data, i32(len(v)), transient)
		case []u8:
			data := rawptr(raw_data(v)) if len(v) > 0 else rawptr(&EMPTY[0])
			bound = sqlite3_bind_blob(stmt, index, data, i32(len(v)), transient)
		}
		if bound != SQLITE_OK {
			_ = sqlite3_finalize(stmt)
			return nil, .Io
		}
	}
	return stmt, .Ok
}

// Runs one statement to completion and reports the changed row count.
@(private)
execute :: proc(db: rawptr, sql: cstring, args: ..Value) -> (changed: int, status: Status) {
	stmt := prepare(db, sql, args) or_return
	rc := sqlite3_step(stmt)
	for rc == SQLITE_ROW {
		rc = sqlite3_step(stmt)
	}
	finalized := sqlite3_finalize(stmt)
	if rc == SQLITE_BUSY || finalized == SQLITE_BUSY {return 0, .Busy}
	if finalized != SQLITE_OK || rc != SQLITE_DONE {return 0, .Io}
	return int(sqlite3_changes(db)), .Ok
}

// The next row: .Ok, .Not_Found at the end, else a failure.
@(private)
next_row :: proc(stmt: rawptr) -> Status {
	switch sqlite3_step(stmt) {
	case SQLITE_ROW: return .Ok
	case SQLITE_DONE: return .Not_Found
	case SQLITE_BUSY: return .Busy
	}
	return .Io
}

// A temporary copy of one column. Io when the copy fails, so that a value is
// never silently empty.
@(private)
copied :: proc(data: rawptr, size: int, allocation: ^bool = nil) -> (string, Status) {
	if size <= 0 {return "", .Ok}
	if data == nil {return "", .Io}
	out, err := strings.clone(string(([^]u8)(data)[:size]), context.temp_allocator)
	if err != nil {
		if allocation != nil {allocation^ = true}
		return "", .Io
	}
	return out, .Ok
}

@(private)
text_at :: proc(stmt: rawptr, col: i32, allocation: ^bool = nil) -> (string, Status) {
	data := sqlite3_column_text(stmt, col)
	return copied(data, int(sqlite3_column_bytes(stmt, col)), allocation)
}

@(private)
blob_at :: proc(stmt: rawptr, col: i32, allocation: ^bool = nil) -> (string, Status) {
	data := sqlite3_column_blob(stmt, col)
	return copied(data, int(sqlite3_column_bytes(stmt, col)), allocation)
}
