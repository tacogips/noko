#+build darwin
package providerstore

// Private SQLite and libc primitives over Hako's pinned amalgamation archive,
// produced by the locked mise task build:hako-sqlite. Every column is copied
// before the statement steps or finalizes.

import pv ".."

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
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
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	@(private)
	sqlite3_changes :: proc "c" (db: rawptr) -> i32 ---
}

foreign import libc_system "system:c"
@(default_calling_convention = "c")
foreign libc_system {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	sys_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "usleep")
	sys_usleep :: proc(us: u32) -> i32 ---
	@(private, link_name = "acl_get_fd_np")
	sys_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	sys_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "renameatx_np")
	sys_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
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
OPEN_FLAGS :: i32(0x00000002 | 0x01000000) // READWRITE | NOFOLLOW

@(private)
sql_reason :: proc(rc: i32) -> pv.Reason {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE: return .None
	case 5, 6: return .Busy
	case 11, 26: return .Invalid
	}
	return .IO
}

// A statement with a sticky first failure, so callers check once.
@(private)
Stmt :: struct {
	db, handle: rawptr,
	reason:     pv.Reason,
}

@(private)
stmt_open :: proc(db: rawptr, sql: cstring) -> Stmt {
	s := Stmt{db = db}
	s.reason = sql_reason(sqlite3_prepare_v2(db, sql, -1, &s.handle, nil))
	return s
}

@(private)
bind_text :: proc(s: ^Stmt, index: i32, value: string) {
	if s.reason != .None {return}
	empty: u8
	data := raw_data(value)
	if len(value) == 0 {data = &empty}
	// SQLITE_TRANSIENT copies the bytes before returning.
	s.reason = sql_reason(sqlite3_bind_text(s.handle, index, data, i32(len(value)), rawptr(~uintptr(0))))
}

@(private)
bind_int :: proc(s: ^Stmt, index: i32, value: i64) {
	if s.reason != .None {return}
	s.reason = sql_reason(sqlite3_bind_int64(s.handle, index, value))
}

@(private)
next_row :: proc(s: ^Stmt) -> bool {
	if s.reason != .None {return false}
	rc := sqlite3_step(s.handle)
	if rc == SQLITE_ROW {return true}
	s.reason = sql_reason(rc)
	return false
}

@(private)
col_int :: proc(s: ^Stmt, col: i32) -> i64 {
	if sqlite3_column_type(s.handle, col) != SQLITE_INTEGER {
		s.reason = .Invalid
		return 0
	}
	return sqlite3_column_int64(s.handle, col)
}

@(private)
col_text :: proc(s: ^Stmt, col: i32) -> (t: pv.Text) {
	if sqlite3_column_type(s.handle, col) != SQLITE_TEXT {
		s.reason = .Invalid
		return
	}
	data := sqlite3_column_text(s.handle, col)
	n := int(sqlite3_column_bytes(s.handle, col))
	if data == nil || n < 0 || n > pv.MAX_MODEL {
		s.reason = .Invalid
		return
	}
	t, _ = pv.text_make(string(([^]u8)(data)[:n]))
	return
}

@(private)
stmt_close :: proc(s: ^Stmt) -> pv.Reason {
	if s.handle != nil {
		rc := sqlite3_finalize(s.handle)
		s.handle = nil
		if s.reason == .None {s.reason = sql_reason(rc)}
	}
	return s.reason
}

// Run a statement that returns no row and changes exactly want rows. A
// negative want skips the count.
@(private)
stmt_exec :: proc(s: ^Stmt, want: int) -> pv.Reason {
	if next_row(s) {s.reason = .Invalid}
	if s.reason == .None && want >= 0 && int(sqlite3_changes(s.db)) != want {s.reason = .Invalid}
	return stmt_close(s)
}

@(private)
exec :: proc(db: rawptr, sql: cstring) -> pv.Reason {
	s := stmt_open(db, sql)
	return stmt_exec(&s, -1)
}
