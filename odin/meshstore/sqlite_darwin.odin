#+build darwin
package meshstore

// Private SQLite primitives over Hako's pinned archive built by the locked
// mise task build:hako-sqlite. Every value is bound and every statement is
// finalized by its caller. Nothing here is visible outside the package.

import "core:mem"
import "core:strings"

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"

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
	sqlite3_limit :: proc "c" (db: rawptr, id, value: i32) -> i32 ---
	sqlite3_get_autocommit :: proc "c" (db: rawptr) -> i32 ---
}

when ODIN_TEST {
	foreign sqlite {
		@(private)
		sqlite3_stmt_status :: proc "c" (stmt: rawptr, op, reset: i32) -> i32 ---
	}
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
SQLITE_CONSTRAINT :: 19
@(private)
SQLITE_NOTADB :: 26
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
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_OPEN_NOFOLLOW :: 0x01000000
@(private)
SQLITE_LIMIT_LENGTH :: 0
@(private)
LENGTH_LIMIT :: 1 << 20
@(private)
BUSY_MS :: 5000

@(private)
rc_error :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE:
		return .None
	case SQLITE_BUSY, SQLITE_LOCKED:
		return .Busy
	case SQLITE_NOMEM:
		return .Out_Of_Memory
	case SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_CONSTRAINT:
		return .Corrupt
	}
	return .IO
}

// A bound text argument. A nil value binds NULL.
@(private)
Arg :: Maybe(string)

@(private)
prepare :: proc(db: rawptr, sql: cstring, args: []Arg) -> (stmt: rawptr, err: Error) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK {
		if stmt != nil {
			_ = sqlite3_finalize(stmt)
		}
		return nil, rc_error(rc)
	}
	for arg, i in args {
		text, present := arg.?
		if !present {
			continue // unbound parameters are NULL
		}
		if len(text) > LENGTH_LIMIT {
			_ = sqlite3_finalize(stmt)
			return nil, .Invalid
		}
		// A non-nil pointer keeps empty text distinct from NULL. SQLite copies.
		empty: u8
		data := raw_data(text)
		if len(text) == 0 {
			data = &empty
		}
		rc = sqlite3_bind_text(stmt, i32(i + 1), data, i32(len(text)), rawptr(~uintptr(0)))
		if rc != SQLITE_OK {
			_ = sqlite3_finalize(stmt)
			return nil, rc_error(rc)
		}
	}
	return stmt, .None
}

// Run one statement to completion, discarding rows.
@(private)
exec :: proc(db: rawptr, sql: cstring, args: ..Arg) -> Error {
	stmt := prepare(db, sql, args) or_return
	defer sqlite3_finalize(stmt)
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

// Advance a statement. False with no error is the normal end.
@(private)
next_row :: proc(stmt: rawptr) -> (more: bool, err: Error) {
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW {
		return true, .None
	}
	if rc == SQLITE_DONE {
		return false, .None
	}
	return false, rc_error(rc)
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

// Text borrowed until the statement steps or is finalized.
@(private)
col_view :: proc(stmt: rawptr, col: i32) -> (string, Error) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {
		return "", .Corrupt
	}
	data := sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil || n < 0 {
		return "", .Corrupt
	}
	return string(([^]u8)(data)[:n]), .None
}

@(private)
col_owned :: proc(stmt: rawptr, col: i32, allocator: mem.Allocator) -> (string, Error) {
	view, err := col_view(stmt, col)
	if err != .None {
		return "", err
	}
	copied, cerr := strings.clone(view, allocator)
	if cerr != nil {
		return "", .Out_Of_Memory
	}
	return copied, .None
}

// One integer from a query that returns exactly one row.
@(private)
scalar :: proc(db: rawptr, sql: cstring, args: ..Arg) -> (value: i64, err: Error) {
	stmt := prepare(db, sql, args) or_return
	defer sqlite3_finalize(stmt)
	more := next_row(stmt) or_return
	if !more {
		return 0, .Corrupt
	}
	return col_int(stmt, 0)
}

// True when a one column text query returns exactly one row with the expected
// value and then ends. A further row is a mismatch: PRAGMA quick_check reports
// several faults as several rows. A failed step or finalize is an error.
@(private)
text_is :: proc(db: rawptr, sql: cstring, want: string) -> (same: bool, err: Error) {
	stmt := prepare(db, sql, nil) or_return
	more, failed := next_row(stmt)
	matched := false
	if failed == .None && more {
		// got borrows the statement, so it is compared before the next step.
		got: string
		got, failed = col_view(stmt, 0)
		matched = failed == .None && got == want
		if matched {
			more, failed = next_row(stmt)
			matched = !more
		}
	}
	finished := rc_error(sqlite3_finalize(stmt))
	if failed == .None {failed = finished}
	if failed != .None {return false, failed}
	return matched, .None
}
