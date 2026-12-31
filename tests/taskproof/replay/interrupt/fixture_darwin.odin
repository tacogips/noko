#+build darwin
package interrupt

import "core:mem"
import "core:strings"
import "core:sys/posix"
import tc "../../../../odin/taskcommand"
import tr "../../../../odin/taskreconcile"
import local "../../../../odin/taskreconcile/local"

foreign import sqlite "../../../../vendor/hako/.raven/libhako_sqlite.a"

@(private = "file")
foreign sqlite {
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	sqlite3_exec :: proc "c" (db: rawptr, sql: cstring, cb, arg: rawptr, err: ^cstring) -> i32 ---
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, n: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	sqlite3_errmsg :: proc "c" (db: rawptr) -> cstring ---
}

@(private)
Fixture :: struct {
	dir, database: cstring,
	owner: local.Run_Owner,
	last: Observed,
	checkpoint: local.Run_Guard_Observation,
	clock: Clock_Readings,
	mode: string,
	entries: i64, // invocation counter at the replay-owned synthetic executor boundary
	active, stopped, lost, warned: bool,
	captured_cause: string,
}

@(private)
Clock_Readings :: struct {
	wall, tick, poll_wall, poll_tick, anchor_tick: i64,
	polled: bool,
	wall_ms, idle_ms: tc.Count_Fact,
}

@(private)
BASE_NS :: i64(1_700_000_000_000_000_000)
@(private)
MS :: tc.NANOS_PER_MILLI

@(private)
instant :: proc(offset: i64) -> tr.Instant {
	return tr.from_unix_nanos(BASE_NS + offset)
}

@(private)
offset_of :: proc(text: string) -> (offset: i64, ok: bool) {
	if text == "" {return 0, true}
	at := tr.parse_rfc3339(text) or_return
	if at.seconds < BASE_NS / tr.NANOS_PER_SECOND ||
	   at.seconds > BASE_NS / tr.NANOS_PER_SECOND + 1 {return 0, false}
	return (at.seconds - BASE_NS / tr.NANOS_PER_SECOND) * tr.NANOS_PER_SECOND + i64(at.nanos), true
}

@(private = "file")
WORK_SCHEMA :: #load("../../../task_command/schema.sql", string)

@(private = "file")
RUNTIME_SCHEMA :: #load("../../../task_reconcile/schema.sql", string)

@(private = "file")
SEED :: `PRAGMA user_version=15;
INSERT INTO work_intents VALUES('intent','{}');
CREATE TABLE workflows (id TEXT PRIMARY KEY, definition_json TEXT NOT NULL, payloads_json TEXT NOT NULL,
	digest TEXT NOT NULL, source_kind TEXT NOT NULL, source_scope TEXT, active INTEGER NOT NULL, revision INTEGER NOT NULL);
INSERT INTO workflows VALUES('w','{"id":"w","nodes":[{"id":"one","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}}],"steps":[{"id":"one","nodeId":"one"}]}','{}','digest','user',NULL,1,1);
INSERT INTO workflows VALUES('nested-root','{"id":"nested-root","nodes":[
 {"id":"one","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}},
 {"id":"after","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}}],
 "steps":[{"id":"one","nodeId":"one","transitions":[{"toWorkflowId":"w","toStepId":"one","resumeStepId":"after"}]},
 {"id":"after","nodeId":"after"}]}','{}','digest-nested','user',NULL,1,1);
INSERT INTO work_tasks VALUES('interrupt','intent',1,0,'ready','{"id":"interrupt","intentId":"intent","state":"ready","version":1,"fence":0,"title":"Interrupt fixture","instruction":"Local replay","dependsOn":[],"trigger":{"kind":"manual"},"plan":{"kind":"workflow","workflow":{"name":"w"}},"completion":{"gates":[],"verification":[],"acceptance":[],"requiresHumanAccept":false},"director":{"deterministic":{"rerunOnAdapterFailure":false,"rerunOnNodeTimeout":false,"rerunOnInactivity":false,"recoverOnGateRejection":false,"handoverOnInactivity":false}}}');`

@(private)
open_fixture :: proc(f: ^Fixture) -> bool {
	base := posix.getenv("TMPDIR")
	if base == nil || base == "" {return false}
	pattern, path_error := strings.concatenate({string(base), "/taskproof-interrupt.XXXXXX"}, context.allocator)
	if path_error != nil {return false}
	template, allocation := strings.clone_to_cstring(pattern, context.allocator)
	if allocation != nil {return false}
	made := posix.mkdtemp(cast([^]u8)template)
	if made == nil {return false}
	f.dir = made
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(made, raw_data(resolved[:]))
	if real == nil {return false}
	path, join_error := strings.concatenate({string(real), "/db.sqlite"}, context.allocator)
	if join_error != nil {return false}
	database, db_error := strings.clone_to_cstring(path, context.allocator)
	if db_error != nil {return false}
	fd := posix.open(database, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	f.database = database
	if posix.close(fd) != .OK {return false}
	if execute(f, WORK_SCHEMA) != "" {return false}
	runtime := RUNTIME_SCHEMA
	for line in strings.split_lines_iterator(&runtime) {
		if strings.has_prefix(line, "CREATE TABLE workflow_") && execute(f, line) != "" {return false}
	}
	return execute(f, SEED) == ""
}

@(private)
close_fixture :: proc(f: ^Fixture) -> bool {
	if f.dir == nil {return true}
	ok := true
	for leaf in ([]string{"/db.sqlite-wal", "/db.sqlite-shm", "/db.sqlite-journal", "/owner.lock", "/db.sqlite"}) {
		path, join_error := strings.concatenate({string(f.dir), leaf}, context.allocator)
		if join_error != nil {ok = false; continue}
		entry, allocation := strings.clone_to_cstring(path, context.allocator)
		if allocation != nil {ok = false; continue}
		status := posix.unlink(entry)
		if status != .OK && posix.errno() != .ENOENT {ok = false}
	}
	return posix.rmdir(f.dir) == .OK && ok
}

@(private = "file")
sqlite_message :: proc(db: rawptr) -> string {
	message, err := strings.clone(string(sqlite3_errmsg(db)), context.allocator)
	return message if err == nil else "SQLite error (diagnostic allocation failed)"
}

@(private)
execute :: proc(f: ^Fixture, sql: string) -> string {
	command, allocation := strings.clone_to_cstring(sql, context.allocator)
	if allocation != nil {return "fixture SQL allocation failed"}
	db: rawptr
	opened := sqlite3_open_v2(f.database, &db, 0x2 | 0x01000000, nil)
	problem := "fixture writer open failed" if opened != 0 else ""
	if opened == 0 && sqlite3_exec(db, command, nil, nil, nil) != 0 {problem = sqlite_message(db)}
	if db != nil && sqlite3_close(db) != 0 {return "fixture writer close failed"}
	return problem
}

@(private)
query :: proc(f: ^Fixture, sql: cstring) -> (string, string) {
	db, stmt: rawptr
	opened := sqlite3_open_v2(f.database, &db, 0x1 | 0x01000000, nil)
	value: string
	problem := "fixture reader open failed" if opened != 0 else ""
	if opened == 0 {
		if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != 0 || stmt == nil {
			problem = sqlite_message(db)
		} else if sqlite3_step(stmt) != 100 {
			problem = "fixture query returned no observation"
		} else {
			allocation: mem.Allocator_Error
			value, allocation = strings.clone(string(cast(cstring)sqlite3_column_text(stmt, 0)), context.allocator)
			if allocation != nil || sqlite3_step(stmt) != 101 {problem = "fixture query did not return one value"}
		}
	}
	if stmt != nil && sqlite3_finalize(stmt) != 0 {problem = "fixture query finalize failed"}
	if db != nil && sqlite3_close(db) != 0 {problem = "fixture reader close failed"}
	return value, problem
}
