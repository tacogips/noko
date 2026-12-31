#+test
#+build darwin
package workhost

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import tc "../taskcommand"
import trl "../taskreconcile/local"

foreign import fixture_sqlite "../../vendor/hako/.raven/libhako_sqlite.a"
foreign fixture_sqlite {
	@(link_name = "sqlite3_open_v2", private)
	fixture_open_sqlite :: proc "c" (path: cstring, handle: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(link_name = "sqlite3_close", private)
	fixture_close_sqlite :: proc "c" (handle: rawptr) -> i32 ---
	@(link_name = "sqlite3_prepare_v2", private)
	fixture_prepare :: proc "c" (handle: rawptr, sql: cstring, bytes: i32, statement: ^rawptr, tail: ^cstring) -> i32 ---
	@(link_name = "sqlite3_step", private)
	fixture_step :: proc "c" (statement: rawptr) -> i32 ---
	@(link_name = "sqlite3_finalize", private)
	fixture_finalize :: proc "c" (statement: rawptr) -> i32 ---
	@(link_name = "sqlite3_column_int64", private)
	fixture_int :: proc "c" (statement: rawptr, column: i32) -> i64 ---
}

WORK_SCHEMA :: #load("../../tests/task_command/schema.sql", string)
RUNTIME_SCHEMA :: #load("../../tests/task_reconcile/schema.sql", string)

FIXTURE_WORKFLOWS :: [?]cstring{
	`CREATE TABLE workflows (id TEXT PRIMARY KEY, definition_json TEXT NOT NULL, payloads_json TEXT NOT NULL,
		digest TEXT NOT NULL, source_kind TEXT NOT NULL, source_scope TEXT, active INTEGER NOT NULL, revision INTEGER NOT NULL)`,
	`INSERT INTO workflows VALUES('chain',
	 '{"id":"chain","nodes":[
	 {"id":"first","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"one":1}}},
	 {"id":"second","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"two":2}}}],
	 "steps":[{"id":"first","nodeId":"first","transitions":[{"toStepId":"second"}]},{"id":"second","nodeId":"second"}]}',
	 '{}','digest-chain','user',NULL,1,1)`,
	`INSERT INTO workflows VALUES('caller',
	 '{"id":"caller","nodes":[
	 {"id":"first","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"one":1}}},
	 {"id":"after","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"three":3}}}],
	 "steps":[{"id":"first","nodeId":"first","transitions":[{"toWorkflowId":"chain","toStepId":"first","resumeStepId":"after"}]},
	 {"id":"after","nodeId":"after"}]}',
	 '{}','digest-caller','user',NULL,1,1)`,
}

fixture_exec :: proc(handle: rawptr, sql: cstring, query := false) -> (i64, bool) {
	statement: rawptr
	if fixture_prepare(handle, sql, -1, &statement, nil) != 0 || statement == nil {return 0, false}
	status := fixture_step(statement)
	value: i64
	if query && status == 100 {
		value = fixture_int(statement, 0)
		status = fixture_step(statement)
	} else if query {
		_ = fixture_finalize(statement)
		return 0, false
	}
	closed := fixture_finalize(statement) == 0
	return value, status == 101 && closed
}

fixture_db :: proc(t: ^testing.T) -> (database, directory: string) {
	base := posix.getenv("TMPDIR")
	if !testing.expect(t, base != nil, "use a private TMPDIR") {return "", ""}
	pattern, err := strings.concatenate({string(base), "/workhost-guard.XXXXXX"})
	if !testing.expect(t, err == nil) {return "", ""}
	template, allocation := strings.clone_to_cstring(pattern)
	if !testing.expect(t, allocation == nil) {return "", ""}
	made := posix.mkdtemp(cast([^]u8)template)
	if !testing.expect(t, made != nil) {return "", ""}
	resolved: [posix.PATH_MAX]u8
	canonical := posix.realpath(made, raw_data(resolved[:]))
	if !testing.expect(t, canonical != nil) {return "", string(made)}
	dir, dir_err := strings.clone(string(canonical))
	if !testing.expect(t, dir_err == nil) {return "", string(made)}
	path, path_err := strings.concatenate({dir, "/db.sqlite"})
	if !testing.expect(t, path_err == nil) {return "", dir}
	file, file_err := strings.clone_to_cstring(path)
	if !testing.expect(t, file_err == nil) {return "", dir}
	fd := posix.open(file, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if !testing.expect(t, fd >= 0) {return "", dir}
	if !testing.expect(t, posix.close(fd) == .OK) {return "", dir}
	return path, dir
}

fixture_cleanup :: proc(t: ^testing.T, directory: string) {
	if directory == "" {return}
	for name in ([?]string{"/db.sqlite", "/db.sqlite-wal", "/db.sqlite-shm", "/db.sqlite-journal", "/owner.lock"}) {
		path, err := strings.concatenate({directory, name})
		if !testing.expect(t, err == nil) {continue}
		cpath, allocation := strings.clone_to_cstring(path)
		if testing.expect(t, allocation == nil) {_ = posix.unlink(cpath)}
	}
	dir, err := strings.clone_to_cstring(directory)
	if testing.expect(t, err == nil) {testing.expect(t, posix.rmdir(dir) == .OK)}
}

fixture_open :: proc(t: ^testing.T, database: string, flags: i32) -> rawptr {
	path, err := strings.clone_to_cstring(database)
	if !testing.expect(t, err == nil) {return nil}
	handle: rawptr
	if !testing.expect_value(t, fixture_open_sqlite(path, &handle, flags, nil), i32(0)) {
		if handle != nil {_ = fixture_close_sqlite(handle)}
		return nil
	}
	return handle
}

fixture_task :: proc(t: ^testing.T, database, guard, workflow: string, escalation: bool) -> bool {
	handle := fixture_open(t, database, 6)
	if handle == nil {return false}
	for schema in ([?]string{WORK_SCHEMA, RUNTIME_SCHEMA}) {
		rest := schema
		for line in strings.split_lines_iterator(&rest) {
			if line == "" || (schema == RUNTIME_SCHEMA && !strings.has_prefix(line, "CREATE TABLE workflow_")) {continue}
			sql, err := strings.clone_to_cstring(line)
			if !testing.expect(t, err == nil) {
				_ = fixture_close_sqlite(handle)
				return false
			}
			_, valid := fixture_exec(handle, sql)
			if !testing.expect(t, valid, line) {
				_ = fixture_close_sqlite(handle)
				return false
			}
		}
	}
	for sql in ([?]cstring{"PRAGMA user_version=15", "INSERT INTO work_intents VALUES('intent','{}')"}) {
		_, valid := fixture_exec(handle, sql)
		testing.expect(t, valid, string(sql))
	}
	for sql in FIXTURE_WORKFLOWS {
		_, valid := fixture_exec(handle, sql)
		testing.expect(t, valid, string(sql))
	}
	row := fmt.tprintf(`INSERT INTO work_tasks VALUES('task-1','intent',1,0,'ready',
	 '{{"id":"task-1","intentId":"intent","dependsOn":[],"title":"fixture","instruction":"fixture",
	 "plan":{{"kind":"workflow","workflow":{{"name":"%s"}}}},"guard":%s,"state":"ready","version":1,"fence":0,
	 "completion":{{"gates":[],"verification":[],"acceptance":[],"requiresHumanAccept":false}},
	 "director":{{"deterministic":{{"rerunOnAdapterFailure":true,"rerunOnNodeTimeout":true,"rerunOnInactivity":true,
	 "recoverOnGateRejection":true,"handoverOnInactivity":false}},"agentWorkflow":{{"name":"chain"}},
	 "humanEscalation":{{"escalateOnGuardViolation":%v}}}},"trigger":{{"kind":"manual"}}}}')`, workflow, guard, escalation)
	sql, err := strings.clone_to_cstring(row)
	if !testing.expect(t, err == nil) {
		_ = fixture_close_sqlite(handle)
		return false
	}
	_, valid := fixture_exec(handle, sql)
	closed := fixture_close_sqlite(handle)
	return testing.expect(t, valid, row) && testing.expect_value(t, closed, i32(0))
}

fixture_read :: proc(t: ^testing.T, database: string, sql: cstring) -> i64 {
	handle := fixture_open(t, database, 1)
	if handle == nil {return -1}
	value, ok := fixture_exec(handle, sql, query = true)
	closed := fixture_close_sqlite(handle)
	if !testing.expect(t, ok, string(sql)) || !testing.expect_value(t, closed, i32(0)) {return -1}
	return value
}

fixture_submit :: proc(t: ^testing.T, host: ^Task_Run_Host, database: string) -> ^Task_Run_Job {
	rows, message := trl.read_tasks(database, "task-1")
	if !testing.expect_value(t, message, "") || !testing.expect_value(t, len(rows), 1) {return nil}
	task, parsed := tc.json_parse(rows[0])
	if !testing.expect(t, parsed) {return nil}
	job, failure := task_run_host_submit(host, database, "task-1", task)
	testing.expect_value(t, failure, "")
	testing.expect(t, job != nil)
	return job
}
