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
 sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
 sqlite3_limit :: proc "c" (db: rawptr, id: i32, value: i32) -> i32 ---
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
SQL_READONLY_NOFOLLOW :: 0x01000001
@(private)
SQL_LIMIT_LENGTH :: 0

@(private)
Cell :: union {
	i64,
	string,
	[]u8,
}

@(private)
bind_cells :: proc(statement: rawptr, binds: []Cell) -> bool {
	// SQLITE_TRANSIENT copies the bytes before the bind returns.
	transient := rawptr(uintptr(max(uint)))
	empty: u8
	if len(binds) >= int(max(i32)) {return false}
	for bind, i in binds {
		index := i32(i + 1)
		code: i32
		switch value in bind {
		case i64:
			code = sqlite3_bind_int64(statement, index, value)
		case string:
			if len(value) > int(max(i32)) {return false}
			// A non-nil pointer distinguishes empty text from NULL.
			data: rawptr = raw_data(value)
			if len(value) == 0 {data = &empty}
			code = sqlite3_bind_text(statement, index, data, i32(len(value)), transient)
		case []u8:
			if len(value) > int(max(i32)) {return false}
			data: rawptr = raw_data(value)
			if len(value) == 0 {data = &empty}
			code = sqlite3_bind_blob(statement, index, data, i32(len(value)), transient)
		}
		if code != SQL_OK {return false}
	}
	return true
}

// Every row or nothing: a lost row or cell must never look like absence.
@(private)
collect_rows :: proc(statement: rawptr, typed: bool) -> (rows: [][]Cell, ok: bool) {
	out, out_err := make([dynamic][]Cell)
	if out_err != nil {return nil, false}
	total := 0
	for {
		code := sqlite3_step(statement)
		if code == SQL_DONE {break}
		if code != SQL_ROW || len(out) >= ENTRY_LIMIT {return nil, false}
		columns := sqlite3_column_count(statement)
		if columns < 0 {return nil, false}
		row, row_err := make([]Cell, int(columns))
		if row_err != nil {return nil, false}
		for column in 0 ..< columns {
			kind := sqlite3_column_type(statement, column)
			// The schema has no nullable or floating point column.
			if kind != 1 && kind != 3 && kind != 4 {return nil, false}
			if kind == 1 {
				row[column] = sqlite3_column_int64(statement, column)
				continue
			}
			data := sqlite3_column_blob(statement, column) if kind == 4 else sqlite3_column_text(statement, column)
			size := int(sqlite3_column_bytes(statement, column))
			if size < 0 || size > DOCUMENT_LIMIT || (data == nil && (size > 0 || kind == 3)) {return nil, false}
			if typed && size > VISIBLE_BYTES_LIMIT - total {return nil, false}
			if typed {total += size}
			value := ""
			if size > 0 {
				copied, failed := strings.clone(string(([^]u8)(data)[:size]))
				if failed != nil {return nil, false}
				value = copied
			}
			row[column] = transmute([]u8)value if typed && kind == 4 else Cell(value)
		}
		if count, failed := append(&out, row); failed != nil || count != 1 {return nil, false}
	}
	return out[:], true
}

// Run one fixed statement. Each row is returned as text or integer cells.
@(private)
query :: proc(db: rawptr, sql: string, binds: []Cell = nil, typed := false) -> (rows: [][]Cell, ok: bool) {
	text, text_err := strings.clone_to_cstring(sql)
	if text_err != nil {return nil, false}
	statement: rawptr
	if sqlite3_prepare_v2(db, text, -1, &statement, nil) != SQL_OK {return nil, false}
	collected: [][]Cell
	good := bind_cells(statement, binds)
	if good {collected, good = collect_rows(statement, typed)}
	if sqlite3_finalize(statement) != SQL_OK || !good {return nil, false}
	return collected, true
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

// Tests refuse one configuration statement and count the closes.
@(private)
Open_Observer :: struct {
	refuse:          string,
	refused, closed: int,
}

@(private)
close_database :: proc(db: rawptr, observer: ^Open_Observer = nil) {
	if db != nil && sqlite3_close(db) == SQL_OK && observer != nil {observer.closed += 1}
}

@(private)
MEMORY_DATABASE :: ":memory:"

@(private)
SETTINGS := [5]string{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA synchronous=FULL", "PRAGMA fullfsync=ON", "PRAGMA busy_timeout=0"}

// Open a private database. A file is created owner only and never through a link.
@(private)
open_database :: proc(path: string) -> (rawptr, bool) {
	return open_database_observed(path, nil)
}

// The local handle is owned here until all configuration has succeeded.
@(private)
open_database_observed :: proc(path: string, observer: ^Open_Observer) -> (rawptr, bool) {
	b: Path_Buffer
	name := cstr(path, &b)
	// SQLite reads a missing name as a temporary database.
	if name == nil || path == "" {return nil, false}
	if path != MEMORY_DATABASE {
		parent, leaf := parent_of(path)
		dir, found := open_dir(parent, true)
		if found != .Found {return nil, false}
		defer close_fd(dir)
		leaf_buffer: Path_Buffer
		fd := i32(posix.openat(posix.FD(dir), cstr(leaf, &leaf_buffer), {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, private_mode(0o600)))
		if fd < 0 {return nil, false}
		close_fd(fd)
	}
	db: rawptr
	if sqlite3_open(name, &db) != SQL_OK {
		close_database(db, observer)
		return nil, false
	}
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 {
		extension: i32
		if sqlite3_db_config(db, SQL_LOAD_EXTENSION, i32(0), &extension) != SQL_OK || extension != 0 {
			close_database(db, observer)
			return nil, false
		}
	}
	defensive: i32
	if sqlite3_db_config(db, SQL_DEFENSIVE, i32(1), &defensive) != SQL_OK || defensive != 1 {
		close_database(db, observer)
		return nil, false
	}
	for setting in SETTINGS {
		refused := observer != nil && observer.refuse == setting
		if refused {observer.refused += 1}
		if refused || !execute_sql(db, setting) {
			close_database(db, observer)
			return nil, false
		}
	}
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
	rows := query(db, "SELECT lock_digest, generation FROM package_sync_state WHERE store_scope=?1 AND store_root=?2", {paths.scope, paths.store_root}, typed = true) or_return
	if len(rows) == 0 {return s, true}
	if len(rows) != 1 {return s, false}
	s.digest = text_cell(rows[0], 0) or_return
	s.generation = int_cell(rows[0], 1) or_return
	s.present = true
	return s, true
}

// Retain the directory and file descriptors until the read transaction closes.
@(private)
Read_Database :: struct {
	db: rawptr,
	dir, fd: i32,
	id: Identity,
}

@(private)
read_database_close :: proc(r: ^Read_Database) -> bool {
	closed := r.db == nil || sqlite3_close(r.db) == SQL_OK
	file := close_read_fd(r.fd)
	dir := close_read_fd(r.dir)
	r^ = {dir = -1, fd = -1}
	return closed && file && dir
}

@(private)
private_read_file :: proc(fd: i32) -> (Identity, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	m := meta_of(s)
	return m.id, is_reg(m) && m.mode & 0o077 == 0 && m.links == 1 && s.st_uid == posix.geteuid()
}

@(private)
read_database_bound :: proc(r: Read_Database, path: string) -> bool {
	parent, leaf := parent_of(path)
	data, found := stat_at(r.dir, leaf)
	if found != .Found || data.id != r.id || !directory_bound(parent, r.dir) {return false}
	id, private := private_read_file(r.fd)
	if !private || id != r.id {return false}
	for suffix in ([3]string{"-wal", "-shm", "-journal"}) {
		name := strings.concatenate({leaf, suffix})
		if name == "" {return false}
		_, sidecar := stat_at(r.dir, name)
		if sidecar != .Absent {return false}
	}
	return true
}

@(private)
open_database_read :: proc(path: string) -> (Read_Database, Stat_Result) {
	r := Read_Database{dir = -1, fd = -1}
	if path == "" || path[0] != '/' {return r, .Failed}
	parent, leaf := parent_of(path)
	dir, found := open_dir(parent)
	if found != .Found {return r, found}
	r.dir = dir
	published := false
	defer if !published {_ = read_database_close(&r)}
	b, name: Path_Buffer
	r.fd = i32(posix.openat(posix.FD(dir), cstr(leaf, &b), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if r.fd < 0 {
		absent := c_errno()^ == ENOENT
		closed := read_database_close(&r)
		return {}, .Absent if absent && closed else .Failed
	}
	id, trusted := private_read_file(r.fd)
	r.id = id
	if !trusted || !read_database_bound(r, path) {return {}, .Failed}
	// The package writer uses rollback journaling. Refuse WAL before SQLite
	// opens the file, since read-only WAL access can create shared memory.
	header: [20]u8
	n := posix.pread(posix.FD(r.fd), raw_data(header[:]), len(header), 0)
	for n < 0 && posix.get_errno() == .EINTR {
		n = posix.pread(posix.FD(r.fd), raw_data(header[:]), len(header), 0)
	}
	if n != 0 && (n != len(header) || header[18] != 1 || header[19] != 1) {return {}, .Failed}
	if sqlite3_open_v2(cstr(path, &name), &r.db, SQL_READONLY_NOFOLLOW, nil) != SQL_OK {return {}, .Failed}
	if !read_database_bound(r, path) {return {}, .Failed}
	extension, defensive: i32
	if sqlite3_compileoption_used("OMIT_LOAD_EXTENSION") != 1 &&
	   (sqlite3_db_config(r.db, SQL_LOAD_EXTENSION, i32(0), &extension) != SQL_OK || extension != 0) {return {}, .Failed}
	if sqlite3_db_config(r.db, SQL_DEFENSIVE, i32(1), &defensive) != SQL_OK || defensive != 1 {return {}, .Failed}
	limit :: DOCUMENT_LIMIT + 8192
	_ = sqlite3_limit(r.db, SQL_LIMIT_LENGTH, limit)
	if sqlite3_limit(r.db, SQL_LIMIT_LENGTH, -1) != limit {return {}, .Failed}
	for setting in ([4]string{"PRAGMA foreign_keys=ON", "PRAGMA trusted_schema=OFF", "PRAGMA query_only=ON", "PRAGMA busy_timeout=0"}) {
		if !execute_sql(r.db, setting) {return {}, .Failed}
	}
	published = true
	return r, .Found
}
