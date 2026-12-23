#+build darwin
package instruction_store

// SQLite primitives. The archive is Hako's pinned amalgamation built by the
// locked mise task build:hako-sqlite. Handles never leave the package and a
// statement is finalized by its caller on every exit.

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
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
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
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
SQLITE_BLOB :: 4
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_OPEN_NOFOLLOW :: 0x01000000
@(private)
SQLITE_LIMIT_LENGTH :: 0

@(private)
sql_error :: proc(rc: i32) -> Error {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE: return .None
	case 5, 6, 8: return .Busy
	case 13: return .Full
	case 7: return .Out_Of_Memory
	case 11, 26: return .Corrupt
	case 14: return .Missing
	case 19: return .Conflict
	}
	return .Write_Failed
}

@(private)
prep :: proc(db: rawptr, sql: cstring) -> (rawptr, Error) {
	stmt: rawptr
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	return stmt, sql_error(rc)
}

// Runs one statement to completion, ignoring returned rows.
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
Arg :: union {
	i64,
	[]u8,
}

// Prepare, bind in order, step once and finalize. Only for statements that
// return no row.
@(private)
exec :: proc(db: rawptr, sql: cstring, args: []Arg) -> Error {
	stmt, err := prep(db, sql)
	if err != .None {return err}
	defer _ = sqlite3_finalize(stmt)
	if err = bind(stmt, args); err != .None {return err}
	rc := sqlite3_step(stmt)
	if rc != SQLITE_DONE {return sql_error(rc) == .None ? Error.Write_Failed : sql_error(rc)}
	return .None
}

@(private)
bind :: proc(stmt: rawptr, args: []Arg) -> Error {
	for arg, i in args {
		index := i32(i + 1)
		rc: i32
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, index, v)
		case []u8:
			if len(v) > 8192 {return .Invalid}
			// A non nil pointer keeps an empty blob distinct from NULL. SQLITE_TRANSIENT copies.
			empty: u8
			data := raw_data(v)
			if len(v) == 0 {data = &empty}
			rc = sqlite3_bind_blob(stmt, index, data, i32(len(v)), rawptr(uintptr(max(uint))))
		}
		if e := sql_error(rc); e != .None {return e}
	}
	return .None
}

@(private)
col_u64 :: proc(stmt: rawptr, col: i32) -> (u64, bool) {
	if sqlite3_column_type(stmt, col) != SQLITE_INTEGER {return 0, false}
	v := sqlite3_column_int64(stmt, col)
	if v < 0 {return 0, false}
	return u64(v), true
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
