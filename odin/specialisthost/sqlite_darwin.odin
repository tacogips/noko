package specialisthost

// Bound statements over Hako's pinned amalgamation archive. Signatures match
// the other users of the same archive.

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

when ODIN_TEST {
	foreign sqlite {
		@(private)
		sqlite3_stmt_status :: proc "c" (stmt: rawptr, op, reset: i32) -> i32 ---
	}
	// Virtual machine steps of every statement this thread finished. No product
	// build has it.
	@(private, thread_local)
	vm_steps: int
}

@(private)
finalize :: proc(stmt: rawptr) -> i32 {
	// SQLITE_STMTSTATUS_VM_STEP
	when ODIN_TEST {vm_steps += int(sqlite3_stmt_status(stmt, 4, 0))}
	return sqlite3_finalize(stmt)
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
	Stamp,
}

// One UTC time as "YYYY-MM-DDTHH:MM:SSZ". A value, so that no allocation can
// leave a time short.
@(private)
Stamp :: distinct [20]u8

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
		case Stamp:
			// SQLite copies before the call returns.
			local := v
			rc = sqlite3_bind_text(stmt, index, &local[0], len(local), transient)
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
	if finalize(stmt) != SQLITE_OK || rc != SQLITE_DONE {return 0, false}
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

// A temporary copy of one column that is not NULL. SQLite returns nil when it
// cannot convert the value, which is a failure and not an empty text.
@(private)
column_copy :: proc(stmt: rawptr, column: i32) -> (text: string, ok: bool) {
	data := ([^]u8)(sqlite3_column_text(stmt, column))
	if data == nil {return "", false}
	size := int(sqlite3_column_bytes(stmt, column))
	if size == 0 {return "", true}
	copied, failed := non_zero_make([]u8, size, context.temp_allocator)
	// Odin allocators can return nil data with a nil error.
	if failed != nil || raw_data(copied) == nil {return "", false}
	copy(copied, data[:size])
	return string(copied), true
}

// The first column of every row, as temporary copies. The whole list or
// nothing: a NULL, a failed step, copy or growth returns no list, so that a
// short batch is never taken for the end of the work.
@(private)
query_texts :: proc(db: rawptr, sql: cstring, args: ..Value) -> (texts: [dynamic]string, ok: bool) {
	stmt := prepare(db, sql, args) or_return
	defer _ = finalize(stmt)
	found, failed := make([dynamic]string, context.temp_allocator)
	if failed != nil {return nil, false}
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {return found, true}
		if rc != SQLITE_ROW || sqlite3_column_type(stmt, 0) == SQLITE_NULL {return nil, false}
		text := column_copy(stmt, 0) or_return
		if _, grown := append(&found, text); grown != nil {return nil, false}
	}
}

@(private)
query :: proc(db: rawptr, sql: cstring, columns: int, args: ..Value) -> (row: Row, ok: bool) {
	stmt := prepare(db, sql, args) or_return
	defer _ = finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == SQLITE_DONE {return {}, true}
	if rc != SQLITE_ROW {return {}, false}
	row.found = true
	for i in 0 ..< columns {
		col := i32(i)
		row.null[i] = sqlite3_column_type(stmt, col) == SQLITE_NULL
		if row.null[i] {continue}
		row.integers[i] = sqlite3_column_int64(stmt, col)
		text, copied := column_copy(stmt, col)
		if !copied {return {}, false}
		row.texts[i] = text
	}
	return row, true
}
