#+build darwin
package memoryrecordstore

// Private SQLite primitives over Hako's pinned archive built by the locked
// mise task build:hako-sqlite. No system SQLite. Values are always bound.
// Signatures match the other declarations of these symbols in the program.

import "core:mem"
import "core:strings"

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
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_limit :: proc "c" (db: rawptr, id, value: i32) -> i32 ---
	sqlite3_compileoption_used :: proc "c" (option: cstring) -> i32 ---
	sqlite3_libversion_number :: proc "c" () -> i32 ---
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
SQLITE_NULL :: 5
@(private)
SQLITE_OPEN_READONLY :: 0x1
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_OPEN_NOFOLLOW :: 0x01000000
@(private)
VALUE_LIMIT :: 4 << 20

@(private)
rc_error :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE:
		return .None
	case 5, 6:
		return .Busy
	case 7, 13, 18:
		return .Resource
	case 11, 19, 26:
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
Value :: union {
	i64,
	string, // borrowed until the call returns, copied by SQLite
}

// Prepare and bind. A nil value stays SQL NULL.
@(private)
query :: proc(db: rawptr, sql: cstring, args: ..Value) -> (stmt: rawptr, err: Error) {
	stmt = prepare(db, sql) or_return
	for arg, i in args {
		rc: i32 = SQLITE_OK
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		case string:
			if len(v) < 1 || len(v) > VALUE_LIMIT {
				finish(stmt)
				return nil, .Resource
			}
			// SQLITE_TRANSIENT copies the bytes before the call returns.
			rc = sqlite3_bind_text(stmt, i32(i + 1), raw_data(v), i32(len(v)), rawptr(~uintptr(0)))
		}
		if rc != SQLITE_OK {
			finish(stmt)
			return nil, rc_error(rc)
		}
	}
	return stmt, .None
}

// Run one statement to completion and return the changed row count.
@(private)
run :: proc(db: rawptr, sql: cstring, args: ..Value) -> (changed: int, err: Error) {
	stmt := query(db, sql, ..args) or_return
	defer finish(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {
			return int(sqlite3_changes(db)), .None
		}
		if rc != SQLITE_ROW {
			return 0, rc_error(rc)
		}
	}
}

@(private)
exec :: proc(db: rawptr, sql: cstring) -> Error {
	_, err := run(db, sql)
	return err
}

@(private)
write_one :: proc(db: rawptr, sql: cstring, args: ..Value) -> Error {
	changed := run(db, sql, ..args) or_return
	return .None if changed == 1 else .Corrupt
}

// Step to the next row. done is true after the last one.
@(private)
next_row :: proc(stmt: rawptr) -> (done: bool, err: Error) {
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW {
		return false, .None
	}
	if rc == SQLITE_DONE {
		return true, .None
	}
	return true, rc_error(rc)
}

@(private)
col_int :: proc(stmt: rawptr, col: i32) -> (i64, Error) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {
		return 0, .Corrupt
	}
	return sqlite3_column_int64(stmt, col), .None
}

@(private)
col_is_null :: proc(stmt: rawptr, col: i32) -> bool {
	return sqlite3_column_type(stmt, col) == SQLITE_NULL
}

// Copy a text column before the statement steps again.
@(private)
col_text :: proc(stmt: rawptr, col: i32, allocator: mem.Allocator) -> (string, Error) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {
		return "", .Corrupt
	}
	data := sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil || n < 0 || n > VALUE_LIMIT {
		return "", .Corrupt
	}
	out, aerr := strings.clone(string(([^]u8)(data)[:n]), allocator)
	if aerr != nil {
		return "", .Resource
	}
	return out, .None
}

@(private)
scalar :: proc(db: rawptr, sql: cstring) -> (value: i64, err: Error) {
	stmt := prepare(db, sql) or_return
	defer finish(stmt)
	done := next_row(stmt) or_return
	if done {
		return 0, .Corrupt
	}
	return col_int(stmt, 0)
}
