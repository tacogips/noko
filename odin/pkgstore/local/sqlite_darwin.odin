#+build darwin
// Hako's pinned SQLite, opened with the defensive settings of the catalog.
// The declarations match odin/catalog exactly because the link names are shared.
package pkgstore_local

import "core:strings"
import "core:sys/posix"
import store "../../pkgstore"

foreign import sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
 sqlite3_open :: proc "c" (name: cstring, db: ^rawptr) -> i32 ---
 sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
 sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
 sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
 sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
 sqlite3_bind_int64 :: proc "c" (stmt: rawptr, index: i32, value: i64) -> i32 ---
 sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
 sqlite3_bind_blob :: proc "c" (stmt: rawptr, index: i32, value: rawptr, n: i32, destructor: rawptr) -> i32 ---
 sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
 sqlite3_column_count :: proc "c" (stmt: rawptr) -> i32 ---
 sqlite3_column_type :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
 sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
 sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
 sqlite3_column_int64 :: proc "c" (stmt: rawptr, col: i32) -> i64 ---
 sqlite3_compileoption_used :: proc "c" (option: cstring) -> i32 ---
 sqlite3_db_config :: proc "c" (db: rawptr, op: i32, #c_vararg args: ..any) -> i32 ---
}

@(private)
SQL_OK :: 0
@(private)
SQL_ROW :: 100
@(private)
SQL_DONE :: 101
@(private)
SQL_LOAD_EXTENSION :: 1005
@(private)
SQL_DEFENSIVE :: 1010

@(private)
Cell :: union {
	i64,
	string,
	[]u8,
}

// Run one fixed statement. Each row is returned as text or integer cells.
@(private)
query :: proc(db: rawptr, sql: string, binds: []Cell = nil) -> (rows: [][]Cell, ok: bool) {
	statement: rawptr
	if sqlite3_prepare_v2(db, strings.clone_to_cstring(sql), -1, &statement, nil) != SQL_OK {return nil, false}
	defer _ = sqlite3_finalize(statement)
	// SQLITE_TRANSIENT copies the bytes before the bind returns.
	transient := rawptr(uintptr(max(uint)))
	empty: u8
	for bind, i in binds {
		index := i32(i + 1)
		code: i32
		switch value in bind {
		case i64:
			code = sqlite3_bind_int64(statement, index, value)
		case string:
			// A non-nil pointer distinguishes empty text from NULL.
			data: rawptr = raw_data(value)
			if len(value) == 0 {data = &empty}
			code = sqlite3_bind_text(statement, index, data, i32(len(value)), transient)
		case []u8:
			data: rawptr = raw_data(value)
			if len(value) == 0 {data = &empty}
			code = sqlite3_bind_blob(statement, index, data, i32(len(value)), transient)
		}
		if code != SQL_OK {return nil, false}
	}
	out := make([dynamic][]Cell)
	for {
		code := sqlite3_step(statement)
		if code == SQL_DONE {break}
		if code != SQL_ROW || len(out) >= ENTRY_LIMIT {return nil, false}
		row := make([dynamic]Cell)
		for column in 0 ..< sqlite3_column_count(statement) {
			kind := sqlite3_column_type(statement, column)
			// The schema has no nullable or floating point column.
			if kind == 2 || kind == 5 {return nil, false}
			if kind == 1 {
				append(&row, Cell(sqlite3_column_int64(statement, column)))
				continue
			}
			data := sqlite3_column_blob(statement, column) if kind == 4 else sqlite3_column_text(statement, column)
			size := int(sqlite3_column_bytes(statement, column))
			if size < 0 || size > DOCUMENT_LIMIT {return nil, false}
			value := ""
			if size > 0 {value = strings.clone(string(([^]u8)(data)[:size]))}
			append(&row, Cell(value))
		}
		append(&out, row[:])
	}
	return out[:], true
}

@(private)
execute_sql :: proc(db: rawptr, sql: string, binds: []Cell = nil) -> bool {
	_, ok := query(db, sql, binds)
	return ok
}

@(private)
text_cell :: proc(row: []Cell, at: int) -> (string, bool) {
	if at >= len(row) {return "", false}
	value, ok := row[at].(string)
	return value, ok
}

@(private)
int_cell :: proc(row: []Cell, at: int) -> (i64, bool) {
	if at >= len(row) {return 0, false}
	value, ok := row[at].(i64)
	return value, ok
}

@(private)
close_database :: proc(db: rawptr) {
	if db != nil {_ = sqlite3_close(db)}
}

@(private)
MEMORY_DATABASE :: ":memory:"

// Open a private database. A file is created owner only and never through a link.
@(private)
open_database :: proc(path: string) -> (db: rawptr, ok: bool) {
	if path != MEMORY_DATABASE {
		parent, leaf := parent_of(path)
		dir, found := open_dir(parent, true)
		if found != .Found {return nil, false}
		defer close_fd(dir)
		fd := i32(posix.openat(posix.FD(dir), cstr(leaf), {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, private_mode(0o600)))
		if fd < 0 {return nil, false}
		close_fd(fd)
	}
	if sqlite3_open(cstr(path), &db) != SQL_OK {
		close_database(db)
		return nil, false
	}
	configured := false
	defer if !configured {
		close_database(db)
		db = nil
	}
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
		extension: i32
		if sqlite3_db_config(db, SQL_LOAD_EXTENSION, i32(0), &extension) != SQL_OK || extension != 0 {return}
	}
	defensive: i32
	if sqlite3_db_config(db, SQL_DEFENSIVE, i32(1), &defensive) != SQL_OK || defensive != 1 {return}
	for setting in ([]string{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON", "PRAGMA busy_timeout=0"}) {
		if !execute_sql(db, setting) {return}
	}
	configured = true
	return db, true
}

@(private)
SCHEMA := [2]string {
	"CREATE TABLE IF NOT EXISTS package_sync_state (store_scope TEXT NOT NULL CHECK(store_scope IN ('user', 'project')), store_root TEXT NOT NULL, lock_digest TEXT NOT NULL CHECK(length(lock_digest) = 64), generation INTEGER NOT NULL CHECK(generation >= 1), PRIMARY KEY (store_scope, store_root)) STRICT",
	"CREATE TABLE IF NOT EXISTS package_workflows (store_scope TEXT NOT NULL CHECK(store_scope IN ('user', 'project')), store_root TEXT NOT NULL, package_name TEXT NOT NULL, package_version TEXT NOT NULL, workflow_id TEXT NOT NULL, relative_path TEXT NOT NULL, definition_json BLOB NOT NULL, content_digest TEXT NOT NULL CHECK(length(content_digest) = 64), active INTEGER NOT NULL CHECK(active IN (0, 1)), PRIMARY KEY (store_scope, store_root, package_name, workflow_id)) STRICT",
}

@(private)
TEMPORARY_SCHEMA :: "CREATE TEMP TABLE temp_package_workflows (package_name TEXT NOT NULL, workflow_id TEXT NOT NULL, definition_json BLOB NOT NULL, content_digest TEXT NOT NULL CHECK(length(content_digest) = 64), PRIMARY KEY (package_name, workflow_id)) STRICT"

// The stored sync state of one store. An absent table or row is never synced.
@(private)
sync_state :: proc(db: rawptr, paths: Paths) -> (s: store.Sync_State, ok: bool) {
	tables := query(db, "SELECT count(*) FROM sqlite_schema WHERE type='table' AND name='package_sync_state'") or_return
	if len(tables) != 1 {return s, false}
	count := int_cell(tables[0], 0) or_return
	if count == 0 {return s, true}
	rows := query(db, "SELECT lock_digest, generation FROM package_sync_state WHERE store_scope=?1 AND store_root=?2", {paths.scope, paths.store_root}) or_return
	if len(rows) == 0 {return s, true}
	s.digest = text_cell(rows[0], 0) or_return
	s.generation = int_cell(rows[0], 1) or_return
	s.present = true
	return s, true
}
