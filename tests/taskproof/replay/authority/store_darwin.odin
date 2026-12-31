#+build darwin
package authority

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"

foreign import sqlite "../../../../vendor/hako/.raven/libhako_sqlite.a"

@(default_calling_convention = "c")
foreign sqlite {
	@(private, link_name = "sqlite3_open_v2") sqlite_open :: proc(cstring, ^rawptr, i32, cstring) -> i32 ---
	@(private, link_name = "sqlite3_close") sqlite_close :: proc(rawptr) -> i32 ---
	@(private, link_name = "sqlite3_prepare_v2") sqlite_prepare :: proc(rawptr, cstring, i32, ^rawptr, ^cstring) -> i32 ---
	@(private, link_name = "sqlite3_step") sqlite_step :: proc(rawptr) -> i32 ---
	@(private, link_name = "sqlite3_finalize") sqlite_finalize :: proc(rawptr) -> i32 ---
	@(private, link_name = "sqlite3_column_text") sqlite_text :: proc(rawptr, i32) -> rawptr ---
	@(private, link_name = "sqlite3_errmsg") sqlite_errmsg :: proc(rawptr) -> cstring ---
}

@(private)
Store :: struct {
	path: string,
	files: [5]cstring,
	directory: cstring,
	allocator: mem.Allocator,
}

@(private)
store_open :: proc(s: ^Store, allocator: mem.Allocator) -> bool {
	s.allocator = allocator
	base := posix.getenv("TMPDIR")
	if base == nil {return false}
	pattern, err := strings.concatenate({string(base), "/taskproof-authority.XXXXXX"}, allocator)
	if err != nil {return false}
	template, allocated := strings.clone_to_cstring(pattern, allocator)
	if allocated != nil {return false}
	s.directory = posix.mkdtemp(cast([^]u8)template)
	if s.directory == nil {return false}
	resolved: [posix.PATH_MAX]u8
	canonical := posix.realpath(s.directory, raw_data(resolved[:]))
	if canonical == nil {return false}
	directory, directory_error := strings.clone_to_cstring(string(canonical), allocator)
	if directory_error != nil {return false}
	s.directory = directory
	for name, i in ([?]string{"/db.sqlite", "/owner.lock", "/db.sqlite-journal", "/db.sqlite-wal", "/db.sqlite-shm"}) {
		path, path_error := strings.concatenate({string(directory), name}, allocator)
		if path_error != nil {return false}
		file, file_error := strings.clone_to_cstring(path, allocator)
		if file_error != nil {return false}
		s.files[i] = file
	}
	s.path = string(s.files[0])
	fd := posix.open(s.files[0], {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	if posix.close(fd) != .OK {return false}

	for schema, i in ([?]string{#load("../../../task_command/schema.sql", string), #load("../../../task_reconcile/schema.sql", string)}) {
		rest := schema
		for line in strings.split_lines_iterator(&rest) {
			if line == "" || (i == 1 && !strings.has_prefix(line, "CREATE TABLE workflow_")) {continue}
			if !write_sql(s, line) {return false}
		}
	}
	return write_sql(s, "PRAGMA user_version=15") &&
		write_sql(s, "INSERT INTO work_intents VALUES('intent','{}')") &&
		write_sql(s, `CREATE TABLE workflows(id TEXT PRIMARY KEY, definition_json TEXT NOT NULL, payloads_json TEXT NOT NULL,
			digest TEXT NOT NULL, source_kind TEXT NOT NULL, source_scope TEXT, active INTEGER NOT NULL, revision INTEGER NOT NULL)`) &&
		write_sql(s, `INSERT INTO work_tasks VALUES('task','intent',2,1,'ready','{"id":"task","state":"ready","version":2,"fence":1}')`)
}

@(private)
store_close :: proc(s: ^Store) -> bool {
	if s.directory == nil {return true}
	ok := true
	for file in s.files {
		if file == nil {continue}
		if posix.unlink(file) != .OK && posix.errno() != .ENOENT {ok = false}
	}
	return posix.rmdir(s.directory) == .OK && ok
}

// The query must return exactly one non-null column in one row. Returned text
// is copied before finalization and lives in the replay arena.
@(private)
sql :: proc(s: ^Store, query: string, read: bool) -> (string, bool) {
	command, allocation := strings.clone_to_cstring(query, s.allocator)
	if allocation != nil {return "", false}
	db: rawptr
	if sqlite_open(s.files[0], &db, 1 if read else 2, nil) != 0 {
		if db != nil {_ = sqlite_close(db)}
		return "", false
	}
	stmt: rawptr
	compiled := sqlite_prepare(db, command, -1, &stmt, nil) == 0 && stmt != nil
	valid := false
	result := ""
	if compiled {
		status := sqlite_step(stmt)
		if read && status == 100 {
			value := sqlite_text(stmt, 0)
			if value != nil {
				copying: mem.Allocator_Error
				result, copying = strings.clone(string(cast(cstring)value), s.allocator)
				valid = copying == nil && sqlite_step(stmt) == 101
			}
		} else if !read {
			valid = status == 101
		}
	}
	if !valid {fmt.eprintf("authority SQLite: %s\n", string(sqlite_errmsg(db)))}
	if stmt != nil && sqlite_finalize(stmt) != 0 {valid = false}
	if sqlite_close(db) != 0 {valid = false}
	return result, valid
}

@(private)
write_sql :: proc(s: ^Store, query: string) -> bool {
	_, ok := sql(s, query, false)
	return ok
}

@(private)
read_sql :: proc(s: ^Store, query: string) -> (string, bool) {
	return sql(s, query, true)
}
