#+build darwin
package cache

// Private SQLite primitives over Hako's pinned archive. Declarations shared
// with other packages use the same types.

import "base:runtime"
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
	sqlite3_table_column_metadata :: proc "c" (db: rawptr, schema, table, column: cstring, data_type, collation: ^cstring, not_null, primary, autoincrement: ^i32) -> i32 ---
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_db_config :: proc "c" (db: rawptr, op: i32, #c_vararg args: ..any) -> i32 ---
	sqlite3_create_function_v2 :: proc "c" (db: rawptr, name: cstring, n: i32, rep: i32, app: rawptr, func: proc "c" (ctx: rawptr, argc: i32, argv: [^]rawptr), step: rawptr, final: rawptr, destroy: rawptr) -> i32 ---
	sqlite3_value_text :: proc "c" (value: rawptr) -> rawptr ---
	sqlite3_value_bytes :: proc "c" (value: rawptr) -> i32 ---
	sqlite3_result_text :: proc "c" (ctx: rawptr, data: rawptr, n: i32, destructor: rawptr) ---
	sqlite3_result_error_nomem :: proc "c" (ctx: rawptr) ---
	sqlite3_value_type :: proc "c" (value: rawptr) -> i32 ---
	sqlite3_user_data :: proc "c" (ctx: rawptr) -> rawptr ---
	sqlite3_get_autocommit :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_total_changes :: proc "c" (db: rawptr) -> i32 ---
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
OPEN_READONLY :: 0x1
@(private)
OPEN_READWRITE :: 0x2
@(private)
OPEN_NOFOLLOW :: 0x01000000
@(private)
DBCONFIG_DEFENSIVE :: 1010
@(private)
BUSY_MS :: 5000

@(private)
transient :: proc "contextless" () -> rawptr {
	return rawptr(~uintptr(0))
}

@(private)
rc_error :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE:
		return .None
	case 5, 6:
		return .Busy
	case 11, 26:
		return .Foreign_Database
	case 18:
		return .Oversized
	}
	return .Io
}

@(private)
Arg :: union {
	i64,
	string,
}

// A prepared statement with every argument bound.
@(private)
prepare :: proc(db: rawptr, sql: cstring, args: ..Arg) -> (stmt: rawptr, err: Error) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK {
		finalize(stmt)
		return nil, rc_error(rc)
	}
	for arg, i in args {
		index := i32(i + 1)
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, index, v)
		case string:
			// A non-nil pointer keeps empty text distinct from SQL NULL.
			empty: u8
			data := raw_data(v)
			if len(v) == 0 {
				data = &empty
			}
			rc = sqlite3_bind_text(stmt, index, data, i32(len(v)), transient())
		}
		if rc != SQLITE_OK {
			finalize(stmt)
			return nil, rc_error(rc)
		}
	}
	return stmt, .None
}

@(private)
finalize :: proc(stmt: rawptr) {
	if stmt != nil {
		_ = sqlite3_finalize(stmt)
	}
}

@(private)
step :: proc(stmt: rawptr) -> (row: bool, err: Error) {
	rc := sqlite3_step(stmt)
	if rc == SQLITE_ROW {
		return true, .None
	}
	if rc == SQLITE_DONE {
		return false, .None
	}
	return false, rc_error(rc)
}

// Run one statement, draining rows, and report changed rows.
@(private)
execute :: proc(db: rawptr, sql: cstring, args: ..Arg) -> (changed: i64, err: Error) {
	stmt := prepare(db, sql, ..args) or_return
	defer finalize(stmt)
	for {
		row := step(stmt) or_return
		if !row {
			break
		}
	}
	return i64(sqlite3_changes(db)), .None
}

@(private)
column_int :: proc(stmt: rawptr, col: i32) -> (i64, Error) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {
		return 0, .Foreign_Database
	}
	return sqlite3_column_int64(stmt, col), .None
}

// Text in SQLite's memory, valid until the statement steps or is finalized.
@(private)
column_view :: proc(stmt: rawptr, col: i32) -> (string, Error) {
	if sqlite3_column_type(stmt, col) != SQLITE_TEXT {
		return "", .Foreign_Database
	}
	data := sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil || n < 0 {
		return "", .Io
	}
	return string(([^]u8)(data)[:n]), .None
}

// An owned copy in the current allocator.
@(private)
column_string :: proc(stmt: rawptr, col: i32) -> (text: string, err: Error) {
	view := column_view(stmt, col) or_return
	out, refused := strings.clone(view)
	if refused != nil {
		return "", .Io
	}
	return out, .None
}

@(private)
query_int :: proc(db: rawptr, sql: cstring, args: ..Arg) -> (value: i64, err: Error) {
	stmt := prepare(db, sql, ..args) or_return
	defer finalize(stmt)
	row := step(stmt) or_return
	if !row {
		return 0, .Foreign_Database
	}
	return column_int(stmt, 0)
}

@(private)
query_text :: proc(db: rawptr, sql: cstring) -> (value: string, err: Error) {
	stmt := prepare(db, sql) or_return
	defer finalize(stmt)
	row := step(stmt) or_return
	if !row {
		return "", .Foreign_Database
	}
	return column_string(stmt, 0)
}

// A failed read, copy or conversion fails the statement, so the transaction is
// never published with another key in place of this one.
@(private)
nfc_sql :: proc "c" (ctx: rawptr, argc: i32, argv: [^]rawptr) {
	context = runtime.default_context()
	when CACHE_FAULTS {
		// lifetime: the operation's caller owns the probe past the connection.
		if probe := (^Probe)(sqlite3_user_data(ctx)); probe != nil {
			probe.conversions += 1
			if probe.conversions == probe.refuse_conversion {
				sqlite3_result_error_nomem(ctx)
				return
			}
		}
	}
	data := sqlite3_value_text(argv[0])
	n := int(sqlite3_value_bytes(argv[0]))
	if data == nil && sqlite3_value_type(argv[0]) != SQLITE_NULL {
		sqlite3_result_error_nomem(ctx)
		return
	}
	source := ""
	if data != nil && n > 0 {
		source = string(([^]u8)(data)[:n])
	}
	composed, ok := nfc(source)
	if !ok {
		sqlite3_result_error_nomem(ctx)
		return
	}
	defer delete(composed)
	empty: u8
	out := raw_data(composed)
	if len(composed) == 0 {
		out = &empty
	}
	sqlite3_result_text(ctx, out, i32(len(composed)), transient())
}

// Register cache_nfc, deterministic over UTF-8. probe is nil outside fault builds.
@(private)
register_nfc :: proc(db: rawptr, probe: rawptr) -> bool {
	return sqlite3_create_function_v2(db, "cache_nfc", 1, 1 | 0x800, probe, nfc_sql, nil, nil, nil) == SQLITE_OK
}

@(private)
open_db :: proc(path: string, flags: i32) -> (db: rawptr, err: Error) {
	// SQLite opens a private temporary database for an empty name, which is
	// what a failed path allocation leaves.
	cpath := strings.clone_to_cstring(path)
	if len(path) == 0 || cpath == nil {
		return nil, .Io
	}
	rc := sqlite3_open_v2(cpath, &db, flags, nil)
	if rc != SQLITE_OK {
		close_db(db)
		return nil, rc_error(rc)
	}
	defensive: i32
	// UTF-8 and deterministic.
	if sqlite3_db_config(db, DBCONFIG_DEFENSIVE, i32(1), &defensive) != SQLITE_OK ||
	   defensive != 1 ||
	   sqlite3_busy_timeout(db, BUSY_MS) != SQLITE_OK ||
	   !register_nfc(db, nil) {
		close_db(db)
		return nil, .Io
	}
	return db, .None
}

@(private)
close_db :: proc(db: rawptr) {
	if db != nil {
		_ = sqlite3_close(db)
	}
}
