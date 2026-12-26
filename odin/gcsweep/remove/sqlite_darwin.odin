#+build darwin
package gcsweep_remove

import "core:mem"
import "core:strings"

foreign import gcrm_sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign gcrm_sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_busy_timeout :: proc "c" (db: rawptr, ms: i32) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_reset :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_stmt_status :: proc "c" (stmt: rawptr, op: i32, reset: i32) -> i32 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_extended_errcode :: proc "c" (db: rawptr) -> i32 ---
}

@(private)
OPEN_READONLY :: i32(0x1)
@(private)
OPEN_READWRITE :: i32(0x2)
@(private)
OPEN_URI :: i32(0x40)
@(private)
OPEN_NOFOLLOW :: i32(0x01000000)
@(private)
STEP_ROW :: i32(100)
@(private)
STEP_DONE :: i32(101)
@(private)
TYPE_INTEGER :: i32(1)
@(private)
TYPE_TEXT :: i32(3)
@(private)
TYPE_NULL :: i32(5)
@(private)
CONSTRAINT :: i32(19)
@(private)
FULLSCAN_STEP :: i32(1)

@(private)
Arg :: union {
	i64,
	string,
}

// One connection. `code` keeps the extended result of the first failure, read
// before a rollback replaces it.
@(private)
Db :: struct {
	handle:    rawptr,
	allocator: mem.Allocator, // scratch for statement text
	code:      i32,
}

@(private)
note :: proc(db: ^Db) {
	if db.code == 0 && db.handle != nil {db.code = sqlite3_extended_errcode(db.handle)}
}

// A constraint failure is a veto of the schema, not a broken store.
@(private)
veto :: proc(db: ^Db) -> bool {
	return db.code & 0xff == CONSTRAINT
}

@(private)
bind :: proc(db: ^Db, stmt: rawptr, args: []Arg) -> bool {
	transient := rawptr(uintptr(max(uint)))
	@(static)
	empty: u8
	for arg, i in args {
		rc: i32 = 1
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		case string:
			if len(v) > int(max(i32)) {return false}
			data := raw_data(v)
			if len(v) == 0 {data = &empty}
			rc = sqlite3_bind_text(stmt, i32(i + 1), data, i32(len(v)), transient)
		}
		if rc != 0 {
			note(db)
			return false
		}
	}
	return true
}

@(private)
prepare_text :: proc(db: ^Db, sql: cstring) -> (stmt: rawptr, ok: bool) {
	if sqlite3_prepare_v2(db.handle, sql, -1, &stmt, nil) != 0 || stmt == nil {
		note(db)
		if stmt != nil {_ = sqlite3_finalize(stmt)}
		return nil, false
	}
	return stmt, true
}

@(private)
prepare :: proc(db: ^Db, sql: cstring, args: []Arg = nil) -> (stmt: rawptr, ok: bool) {
	stmt = prepare_text(db, sql) or_return
	if !bind(db, stmt, args) {
		_ = sqlite3_finalize(stmt)
		return nil, false
	}
	return stmt, true
}

// Runs one statement to completion. A non-negative want is the exact number of
// changed rows. `changed` is the number of rows the statement changed.
@(private)
run_counted :: proc(db: ^Db, sql: cstring, args: []Arg = nil) -> (changed: i32, ok: bool) {
	stmt := prepare(db, sql, args) or_return
	rc := sqlite3_step(stmt)
	for rc == STEP_ROW {rc = sqlite3_step(stmt)}
	if rc != STEP_DONE {note(db)}
	changed = sqlite3_changes(db.handle)
	finalized := sqlite3_finalize(stmt)
	return changed, rc == STEP_DONE && finalized == 0
}

@(private)
run :: proc(db: ^Db, sql: cstring, args: []Arg = nil, want: i32 = -1) -> bool {
	changed, ok := run_counted(db, sql, args)
	return ok && (want < 0 || changed == want)
}

// Exactly one INTEGER value.
@(private)
one_integer :: proc(db: ^Db, sql: cstring, args: []Arg = nil) -> (value: i64, ok: bool) {
	stmt := prepare(db, sql, args) or_return
	defer sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc != STEP_ROW || sqlite3_column_type(stmt, 0) != TYPE_INTEGER {
		note(db)
		return 0, false
	}
	value = sqlite3_column_int64(stmt, 0)
	if sqlite3_step(stmt) != STEP_DONE {
		note(db)
		return 0, false
	}
	return value, true
}

// A borrowed view of one TEXT column, valid until the statement steps, resets
// or finalizes. A NULL or any other type is refused.
@(private)
column_view :: proc(stmt: rawptr, col: i32) -> (value: string, ok: bool) {
	if sqlite3_column_type(stmt, col) != TYPE_TEXT {return "", false}
	data := cast([^]u8)sqlite3_column_text(stmt, col)
	n := int(sqlite3_column_bytes(stmt, col))
	if data == nil || n < 0 {return "", false}
	return string(data[:n]), true
}

// A copy of one TEXT column, owned by `allocator`.
@(private)
column_clone :: proc(stmt: rawptr, col: i32, allocator: mem.Allocator) -> (value: string, ok: bool) {
	view := column_view(stmt, col) or_return
	out, err := strings.clone(view, allocator)
	return out, err == nil
}

@(private)
db_open :: proc(db: ^Db, name: string, flags: i32) -> bool {
	target, err := strings.clone_to_cstring(name, db.allocator)
	if err != nil {return false}
	if sqlite3_open_v2(target, &db.handle, flags, nil) != 0 {
		note(db)
		return false
	}
	return sqlite3_busy_timeout(db.handle, 5000) == 0 && run(db, "PRAGMA trusted_schema=OFF")
}

@(private)
db_close :: proc(db: ^Db) {
	if db.handle != nil {_ = sqlite3_close(db.handle)}
	db.handle = nil
}
