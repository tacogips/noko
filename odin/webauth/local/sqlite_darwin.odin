package weblocal

// Private statements over Hako's pinned SQLite archive, produced by the locked
// mise task build:hako-sqlite. The system library is never linked. The session
// table holds only token hashes.

import "core:strings"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_busy_timeout :: proc "c" (db: rawptr, milliseconds: i32) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
	@(private)
	sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
}

@(private)
SQLITE_OK :: 0
@(private)
SQLITE_ROW :: 100
@(private)
SQLITE_DONE :: 101
@(private)
SQLITE_OPEN_READWRITE :: 0x2
@(private)
SQLITE_OPEN_NOFOLLOW :: 0x01000000
@(private)
BUSY_TIMEOUT_MS :: 5000

@(private)
SCHEMA := [?]cstring {
	"CREATE TABLE IF NOT EXISTS web_auth_sessions (token_hash BLOB PRIMARY KEY NOT NULL CHECK(length(token_hash) = 32), user_id BLOB NOT NULL CHECK(length(user_id) = 16), cred_id TEXT NOT NULL CHECK(length(cred_id) > 0), expires_at INTEGER NOT NULL) WITHOUT ROWID",
	"CREATE INDEX IF NOT EXISTS idx_web_auth_sessions_expires ON web_auth_sessions(expires_at)",
	"CREATE INDEX IF NOT EXISTS idx_web_auth_sessions_user ON web_auth_sessions(user_id)",
	"CREATE INDEX IF NOT EXISTS idx_web_auth_sessions_cred ON web_auth_sessions(cred_id)",
}

@(private)
Arg :: union {
	i64,
	[]u8,
	string,
}

@(private)
sql_prepare :: proc(db: rawptr, sql: cstring, args: []Arg) -> (stmt: rawptr, ok: bool) {
	if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {return nil, false}
	// SQLITE_TRANSIENT copies the bytes before returning.
	transient := rawptr(uintptr(max(uint)))
	for a, i in args {
		rc: i32
		switch v in a {
		case i64:
			rc = sqlite3_bind_int64(stmt, i32(i + 1), v)
		case []u8:
			rc = sqlite3_bind_blob(stmt, i32(i + 1), raw_data(v), i32(len(v)), transient)
		case string:
			rc = sqlite3_bind_text(stmt, i32(i + 1), raw_data(v), i32(len(v)), transient)
		}
		if rc != SQLITE_OK {
			_ = sqlite3_finalize(stmt)
			return nil, false
		}
	}
	return stmt, true
}

// One statement that completes without a row.
@(private)
sql_run :: proc(db: rawptr, sql: cstring, args: []Arg = nil) -> bool {
	stmt := sql_prepare(db, sql, args) or_return
	rc := sqlite3_step(stmt)
	fin := sqlite3_finalize(stmt)
	return rc == SQLITE_DONE && fin == SQLITE_OK
}

@(private)
sql_count :: proc(db: rawptr, sql: cstring) -> (value: int, ok: bool) {
	stmt := sql_prepare(db, sql, nil) or_return
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != SQLITE_ROW {return 0, false}
	return int(sqlite3_column_int64(stmt, 0)), true
}

@(private)
Session_Row :: struct {
	found:   bool,
	user:    [16]u8,
	cred_id: string, // owned by the caller allocator
}

@(private)
sql_session :: proc(db: rawptr, hash: []u8, now: i64, allocator := context.allocator) -> (row: Session_Row, ok: bool) {
	stmt := sql_prepare(db, "SELECT user_id, cred_id FROM web_auth_sessions WHERE token_hash=?1 AND expires_at>?2", {hash, now}) or_return
	defer _ = sqlite3_finalize(stmt)
	switch sqlite3_step(stmt) {
	case SQLITE_DONE:
		return {}, true
	case SQLITE_ROW:
	case:
		return {}, false
	}
	user := sqlite3_column_blob(stmt, 0)
	if user == nil || sqlite3_column_bytes(stmt, 0) != 16 {return {}, false}
	copy(row.user[:], ([^]u8)(user)[:16])
	text := sqlite3_column_text(stmt, 1)
	size := int(sqlite3_column_bytes(stmt, 1))
	if text == nil || size <= 0 {return {}, false}
	cred, err := strings.clone(string(([^]u8)(text)[:size]), allocator)
	if err != nil {return {}, false}
	row.cred_id, row.found = cred, true
	return row, true
}

@(private)
sql_open :: proc(path: cstring) -> (db: rawptr, ok: bool) {
	if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) != SQLITE_OK {
		_ = sqlite3_close(db)
		return nil, false
	}
	ready := sqlite3_busy_timeout(db, BUSY_TIMEOUT_MS) == SQLITE_OK
	for statement in SCHEMA {
		ready = ready && sql_run(db, statement)
	}
	if !ready {
		_ = sqlite3_close(db)
		return nil, false
	}
	return db, true
}
