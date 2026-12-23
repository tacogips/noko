#+build darwin
// Private fixed-width calls into Hako's pinned SQLite archive. Hako exposes no
// guarded maintenance handle. Measurement opens read-only, or deserializes a
// private copy of a checkpointed write-ahead file. Only `vacuum_open` requests
// write access and it never creates a file.
package storagecompact_local

import sc ".."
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
	sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
	sqlite3_deserialize :: proc "c" (db: rawptr, schema: cstring, data: [^]u8, size, capacity: i64, flags: u32) -> i32 ---
	sqlite3_db_readonly :: proc "c" (db: rawptr, schema: cstring) -> i32 ---
	sqlite3_file_control :: proc "c" (db: rawptr, schema: cstring, op: i32, arg: rawptr) -> i32 ---
}

@(private)
SQLITE_OK :: i32(0)
@(private)
SQLITE_ROW :: i32(100)
@(private)
SQLITE_DONE :: i32(101)
@(private)
SQLITE_INTEGER :: i32(1)
@(private)
SQLITE_TEXT :: i32(3)
@(private)
OPEN_READONLY :: i32(0x1)
@(private)
OPEN_READWRITE :: i32(0x2)
@(private)
OPEN_CREATE :: i32(0x4)
@(private)
OPEN_NOFOLLOW :: i32(0x01000000)
@(private)
DESERIALIZE_READONLY :: u32(4)
@(private)
FCNTL_HAS_MOVED :: i32(20)

@(private)
sql_refusal :: proc(rc: i32) -> sc.Refusal {
	switch rc & 255 {
	case SQLITE_OK, SQLITE_ROW, SQLITE_DONE: return .None
	case 5, 6: return .Busy
	case 7: return .Allocation
	case 11, 26: return .Corrupt
	}
	return .Sqlite
}

@(private)
prepare :: proc(db: rawptr, sql: cstring) -> (stmt: rawptr, why: sc.Refusal) {
	rc := sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
	if rc != SQLITE_OK {
		_ = sqlite3_finalize(stmt)
		return nil, sql_refusal(rc)
	}
	return stmt, .None
}

@(private)
finish :: proc(stmt: rawptr, why: sc.Refusal) -> sc.Refusal {
	rc := sqlite3_finalize(stmt)
	if why == .None && rc != SQLITE_OK {return .Cleanup}
	return why
}

// Step to completion, ignoring any rows.
@(private)
execute :: proc(db: rawptr, sql: cstring) -> sc.Refusal {
	stmt := prepare(db, sql) or_return
	why := sc.Refusal.None
	for {
		rc := sqlite3_step(stmt)
		if rc == SQLITE_DONE {break}
		if rc != SQLITE_ROW {
			why = sql_refusal(rc)
			break
		}
	}
	return finish(stmt, why)
}

// Exactly one text row equal to `expected`, then DONE.
@(private)
expect_text :: proc(db: rawptr, sql: cstring, expected: string, otherwise: sc.Refusal) -> sc.Refusal {
	stmt := prepare(db, sql) or_return
	why := sc.Refusal.None
	rc := sqlite3_step(stmt)
	switch {
	case rc != SQLITE_ROW: why = sql_refusal(rc) if rc != SQLITE_DONE else otherwise
	case sqlite3_column_type(stmt, 0) != SQLITE_TEXT: why = otherwise
	case:
		data := sqlite3_column_text(stmt, 0)
		n := int(sqlite3_column_bytes(stmt, 0))
		if data == nil || n < 0 || strings.string_from_ptr(cast(^u8)data, n) != expected {
			why = otherwise
		} else if rc = sqlite3_step(stmt); rc != SQLITE_DONE {
			why = sql_refusal(rc) if rc != SQLITE_ROW else otherwise
		}
	}
	return finish(stmt, why)
}

// Exactly one integer row, then DONE.
@(private)
read_integer :: proc(db: rawptr, sql: cstring) -> (value: i64, why: sc.Refusal) {
	stmt := prepare(db, sql) or_return
	rc := sqlite3_step(stmt)
	switch {
	case rc != SQLITE_ROW: why = sql_refusal(rc) if rc != SQLITE_DONE else .Corrupt
	case sqlite3_column_type(stmt, 0) != SQLITE_INTEGER: why = .Corrupt
	case:
		value = sqlite3_column_int64(stmt, 0)
		if rc = sqlite3_step(stmt); rc != SQLITE_DONE {
			why = sql_refusal(rc) if rc != SQLITE_ROW else .Corrupt
		}
	}
	return value, finish(stmt, why)
}

@(private)
read_counts :: proc(db: rawptr, bytes: u64) -> (raw: sc.Raw, why: sc.Refusal) {
	raw.bytes = bytes
	raw.page_count = read_integer(db, "PRAGMA page_count") or_return
	raw.freelist_count = read_integer(db, "PRAGMA freelist_count") or_return
	raw.page_size = read_integer(db, "PRAGMA page_size") or_return
	return raw, .None
}

@(private)
close_database :: proc(db: rawptr, why: sc.Refusal) -> sc.Refusal {
	rc := sqlite3_close(db)
	if why == .None && rc != SQLITE_OK {return .Cleanup}
	return why
}

@(private)
inspect :: proc(db: rawptr, bytes: u64) -> (raw: sc.Raw, why: sc.Refusal) {
	execute(db, "PRAGMA temp_store=MEMORY") or_return
	execute(db, "PRAGMA trusted_schema=OFF") or_return
	execute(db, "BEGIN") or_return
	expect_text(db, "PRAGMA integrity_check(1)", "ok", .Corrupt) or_return
	return read_counts(db, bytes)
}

// Read-only page facts of a rollback database, under SQLite's own locks.
@(private)
measure_file :: proc(path: cstring, bytes: u64) -> (raw: sc.Raw, why: sc.Refusal) {
	db: rawptr
	why = sql_refusal(sqlite3_open_v2(path, &db, OPEN_READONLY | OPEN_NOFOLLOW, nil))
	if why == .None {raw, why = inspect(db, bytes)}
	return raw, close_database(db, why)
}

// Page facts of a private image whose header was rewritten to rollback.
@(private)
measure_image :: proc(image: []u8) -> (raw: sc.Raw, why: sc.Refusal) {
	db: rawptr
	why = sql_refusal(sqlite3_open_v2(":memory:", &db, OPEN_READWRITE | OPEN_CREATE, nil))
	if why == .None {
		why = sql_refusal(
			sqlite3_deserialize(db, "main", raw_data(image), i64(len(image)), i64(len(image)), DESERIALIZE_READONLY),
		)
	}
	if why == .None {raw, why = inspect(db, u64(len(image)))}
	return raw, close_database(db, why)
}

// Open an existing file for writing. The caller owns the handle even on failure.
@(private)
vacuum_open :: proc(path: cstring) -> (db: rawptr, why: sc.Refusal) {
	why = sql_refusal(sqlite3_open_v2(path, &db, OPEN_READWRITE | OPEN_NOFOLLOW, nil))
	if why != .None {return}
	if sqlite3_db_readonly(db, "main") != 0 {return db, .Unsafe}
	why = sql_refusal(sqlite3_busy_timeout(db, 0))
	if why != .None {return}
	moved: i32
	why = sql_refusal(sqlite3_file_control(db, "main", FCNTL_HAS_MOVED, &moved))
	if why == .None && moved != 0 {why = .Changed}
	return
}

// Take the write lock and keep it until close.
@(private)
lock_exclusive :: proc(db: rawptr) -> sc.Refusal {
	expect_text(db, "PRAGMA locking_mode=EXCLUSIVE", "exclusive", .Sqlite) or_return
	execute(db, "BEGIN EXCLUSIVE") or_return
	return execute(db, "COMMIT")
}
