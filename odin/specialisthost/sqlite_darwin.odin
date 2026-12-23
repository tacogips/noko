package specialisthost

// Bound statements over Hako's pinned amalgamation archive. Signatures match
// the other users of the same archive.

import "core:strings"

foreign import sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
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
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

@(private) SQLITE_OK :: 0
@(private) SQLITE_ROW :: 100
@(private) SQLITE_DONE :: 101
@(private) SQLITE_NULL :: 5

@(private)
Value :: union {
	i64,
	string,
	[]u8,
}

// A nil pointer would bind NULL, so empty values point at a static byte.
@(private)
EMPTY := [1]u8{0}

// Copies every argument into the statement. The caller finalizes on success.
@(private)
prepare :: proc(db: rawptr, sql: cstring, args: []Value) -> (stmt: rawptr, ok: bool) {
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
		if stmt != nil {_ = sqlite3_finalize(stmt)}
		return nil, false
	}
	transient := rawptr(~uintptr(0))
	for arg, i in args {
		index := i32(i + 1)
		rc: i32
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, index, v)
		case string:
			data := rawptr(raw_data(v)) if len(v) > 0 else rawptr(&EMPTY[0])
			rc = sqlite3_bind_text(stmt, index, data, i32(len(v)), transient)
		case []u8:
			data := rawptr(raw_data(v)) if len(v) > 0 else rawptr(&EMPTY[0])
			rc = sqlite3_bind_blob(stmt, index, data, i32(len(v)), transient)
		}
		if rc != SQLITE_OK {
			_ = sqlite3_finalize(stmt)
			return nil, false
		}
	}
	return stmt, true
}

// Runs one statement to completion and reports the changed row count.
@(private)
execute :: proc(db: rawptr, sql: cstring, args: ..Value) -> (changed: int, ok: bool) {
	stmt := prepare(db, sql, args) or_return
	rc := sqlite3_step(stmt)
	for rc == SQLITE_ROW {
		rc = sqlite3_step(stmt)
	}
	if sqlite3_finalize(stmt) != SQLITE_OK || rc != SQLITE_DONE {return 0, false}
	return int(sqlite3_changes(db)), true
}

// The first row of a query. Text is a temporary copy.
@(private)
Row :: struct {
	found:    bool,
	null:     [6]bool,
	integers: [6]i64,
	texts:    [6]string,
}

// The first column of every row, as temporary copies.
@(private)
query_texts :: proc(db: rawptr, sql: cstring, args: ..Value) -> (texts: [dynamic]string, ok: bool) {
	texts = make([dynamic]string, context.temp_allocator)
	stmt, prepared := prepare(db, sql, args)
	if !prepared {return texts, false}
	defer _ = sqlite3_finalize(stmt)
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {return texts, true}
		if rc != SQLITE_ROW {return texts, false}
		data := ([^]u8)(sqlite3_column_text(stmt, 0))
		size := int(sqlite3_column_bytes(stmt, 0))
		if data == nil || size == 0 {
			append(&texts, "")
			continue
		}
		append(&texts, strings.clone(string(data[:size]), context.temp_allocator))
	}
}

@(private)
query :: proc(db: rawptr, sql: cstring, columns: int, args: ..Value) -> (row: Row, ok: bool) {
	stmt := prepare(db, sql, args) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {return {}, true}
	if rc != SQLITE_ROW {return {}, false}
	row.found = true
	for i in 0 ..< columns {
		col := i32(i)
		row.null[i] = sqlite3_column_type(stmt, col) == SQLITE_NULL
		if row.null[i] {continue}
		row.integers[i] = sqlite3_column_int64(stmt, col)
		data := ([^]u8)(sqlite3_column_text(stmt, col))
		size := int(sqlite3_column_bytes(stmt, col))
		if data != nil && size > 0 {
			row.texts[i] = strings.clone(string(data[:size]), context.temp_allocator)
		}
	}
	return row, true
}
