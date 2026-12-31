package history

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import tc "../../../../odin/taskcommand"
import tr "../../../../odin/taskreconcile"
import local "../../../../odin/taskreconcile/local"

// Fixture writes and independent reads use the same SQLite dependency as the
// writer. All application transitions go through reconcilestore.
foreign import sqlite "../../../../vendor/hako/.raven/libhako_sqlite.a"
foreign sqlite {
	@(private)
	sqlite3_open_v2 :: proc "c" (name: cstring, db: ^rawptr, flags: i32, vfs: cstring) -> i32 ---
	@(private)
	sqlite3_close :: proc "c" (db: rawptr) -> i32 ---
	@(private)
	sqlite3_prepare_v2 :: proc "c" (db: rawptr, sql: cstring, size: i32, stmt: ^rawptr, tail: ^cstring) -> i32 ---
	@(private)
	sqlite3_bind_text :: proc "c" (stmt: rawptr, index: i32, value: rawptr, size: i32, destructor: rawptr) -> i32 ---
	@(private)
	sqlite3_step :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_finalize :: proc "c" (stmt: rawptr) -> i32 ---
	@(private)
	sqlite3_column_text :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_column_bytes :: proc "c" (stmt: rawptr, col: i32) -> i32 ---
	@(private)
	sqlite3_errmsg :: proc "c" (db: rawptr) -> cstring ---
}

@(private)
Store :: struct {
	dir, path: string,
	allocator: mem.Allocator,
}

@(private)
NOW :: tr.Instant{1_700_000_000, 0}
@(private)
CREDENTIAL :: "0123456789abcdefghijklmnopqrstuv"
@(private)
LAUNCH :: "0123456789abcdefghijklmnopqrstuw"
// RFC 8032 test public key. History never signs or publishes a handover.
@(private)
PUBLIC_KEY :: [32]u8{
	0xd7, 0x5a, 0x98, 0x01, 0x82, 0xb1, 0x0a, 0xb7, 0xd5, 0x4b, 0xfe, 0xd3, 0xc9, 0x64, 0x07, 0x3a,
	0x0e, 0xe1, 0x72, 0xf3, 0xda, 0xa6, 0x23, 0x25, 0xaf, 0x02, 0x1a, 0x68, 0xf7, 0x07, 0x51, 0x1a,
}
@(private)
WORK_SCHEMA :: #load("../../../task_command/schema.sql", string)
@(private)
RUNTIME_SCHEMA :: #load("../../../task_reconcile/schema.sql", string)

@(private)
query :: proc(store: Store, s: Site, sql: string, read: bool, args: ..string) -> (value_out: string, success: bool) {
	a := store.allocator
	path, path_error := strings.clone_to_cstring(store.path, a)
	statement, sql_error := strings.clone_to_cstring(sql, a)
	if path_error != nil || sql_error != nil {
		return "", fail(s, "sqlite.allocate", "success", [2]mem.Allocator_Error{path_error, sql_error})
	}
	db, stmt: rawptr
	read_only :: i32(1)
	read_write :: i32(2)
	no_follow :: i32(0x01000000)
	flags := (read_only if read else read_write) | no_follow
	rc := sqlite3_open_v2(path, &db, flags, nil)
	if rc != 0 || db == nil {
		_ = fail(s, "sqlite.open", 0, rc)
		if db != nil { _ = same(s, "sqlite.close", i32(0), sqlite3_close(db)) }
		return "", false
	}
	rc = sqlite3_prepare_v2(db, statement, -1, &stmt, nil)
	ok := rc == 0 && stmt != nil
	if ok {
		empty: u8
		transient := rawptr(uintptr(max(uint)))
		for value, i in args {
			if i >= int(max(i32)) || len(value) > int(max(i32)) {
				_ = fail(s, "sqlite.bind", "parameter index and length fit i32", [2]int{i, len(value)})
				ok = false
				break
			}
			arg := rawptr(raw_data(value)) if len(value) != 0 else rawptr(&empty)
			if sqlite3_bind_text(stmt, i32(i+1), arg, i32(len(value)), transient) != 0 {
				ok = false
				break
			}
		}
	}
	native: []u8
	step_status: i32
	if ok && read {
		step_status = sqlite3_step(stmt)
		if step_status == 100 {
			column := cast([^]u8)sqlite3_column_text(stmt, 0)
			if column != nil {
				// The next step invalidates this column. Copy it before stepping.
				size := int(sqlite3_column_bytes(stmt, 0))
				allocation: mem.Allocator_Error
				native, allocation = make([]u8, size, a)
				ok = allocation == nil
				if ok {copy(native, column[:size])}
			} else {ok = false}
		} else {ok = false}
	}
	if ok {
		step_status = sqlite3_step(stmt)
		ok = step_status == 101
	}
	if !ok { _ = fail(s, sql, "one successful statement", string(sqlite3_errmsg(db))) }
	finalized := sqlite3_finalize(stmt)
	closed := sqlite3_close(db)
	// Finalize returns the last step error after a failed execution.
	if (finalized != 0 && finalized != step_status) || closed != 0 {
		return "", fail(s, "sqlite.cleanup", [2]i32{}, [2]i32{finalized, closed})
	}
	if !ok {return "", false}
	return string(native), true
}

@(private)
exec_sql :: proc(store: Store, s: Site, sql: string, args: ..string) -> bool {
	_, ok := query(store, s, sql, false, ..args)
	return ok
}

@(private)
read_json :: proc(store: Store, s: Site, sql: string, args: ..string) -> (value_out: tc.Json, success: bool) {
	raw := query(store, s, sql, true, ..args) or_return
	value, ok := tc.json_parse(raw, store.allocator)
	if !ok {return {}, fail(s, sql, "valid JSON", raw)}
	return value, true
}

@(private)
init_store :: proc(store: ^Store, s: Site, allocator: mem.Allocator) -> bool {
	// The coordinator supplies TMPDIR. Refuse a default system location.
	tmp := posix.getenv("TMPDIR")
	if tmp == nil || string(tmp) == "" {return fail(s, "TMPDIR", "coordinator scratch directory", "")}
	pattern, fault := strings.concatenate({string(tmp), "/taskproof-history.XXXXXX"}, allocator)
	if fault != nil {return fail(s, "sqlite.directory", "allocated path", fault)}
	template, allocation := strings.clone_to_cstring(pattern, allocator)
	if allocation != nil {return fail(s, "sqlite.directory", "allocated template", allocation)}
	made := posix.mkdtemp(cast([^]u8)template)
	if made == nil {return fail(s, "sqlite.directory", "private directory", posix.errno())}
	store.dir, store.allocator = string(made), allocator
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(made, raw_data(resolved[:]))
	if real == nil {return fail(s, "sqlite.directory", "canonical path", posix.errno())}
	path, err := strings.concatenate({string(real), "/history.sqlite"}, allocator)
	if err != nil {return fail(s, "sqlite.path", "success", err)}
	store.path = path
	file, file_error := strings.clone_to_cstring(path, allocator)
	if file_error != nil {return fail(s, "sqlite.file", "allocated path", file_error)}
	fd := posix.open(file, {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return fail(s, "sqlite.file", "private file", posix.errno())}
	if close_error := posix.close(fd); close_error != .OK {
		return fail(s, "sqlite.file.close", "OK", close_error)
	}
	for schema in ([2]string{WORK_SCHEMA, RUNTIME_SCHEMA}) {
		rest := schema
		for line in strings.split_lines_iterator(&rest) {
			if line == "" || (schema == RUNTIME_SCHEMA && !strings.has_prefix(line, "CREATE TABLE workflow_")) {continue}
			exec_sql(store^, s, line) or_return
		}
	}
	seed := [?]string{
		"PRAGMA user_version=15",
		"INSERT INTO work_intents VALUES('i','{}')",
		"CREATE TABLE workflows (id TEXT PRIMARY KEY, definition_json TEXT NOT NULL, payloads_json TEXT NOT NULL, digest TEXT NOT NULL, source_kind TEXT NOT NULL, source_scope TEXT, active INTEGER NOT NULL, revision INTEGER NOT NULL)",
		`INSERT INTO workflows VALUES('w','{"id":"w","nodes":[{"id":"review","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}}],"steps":[{"id":"review","nodeId":"review"}]}','{}','digest','user',NULL,1,1)`,
		`INSERT INTO work_tasks VALUES('t','i',1,0,'ready','{"id":"t","intentId":"i","dependsOn":[],"title":"fixture","instruction":"fixture","trigger":{"kind":"manual"},"state":"ready","version":1,"fence":0,"plan":{"kind":"workflow","workflow":{"name":"w"}},"director":{"deterministic":{"rerunOnAdapterFailure":false,"rerunOnNodeTimeout":false,"rerunOnInactivity":false,"recoverOnGateRejection":false,"handoverOnInactivity":false},"humanEscalation":{"escalateOnGuardViolation":true}}}')`,
	}
	for sql in seed {exec_sql(store^, s, sql) or_return}
	return true
}

@(private)
request :: proc(store: Store, s: Site, version: i64) -> (value_out: local.Run_Request, success: bool) {
	rows, failure := local.read_tasks(store.path, "t", store.allocator)
	same(s, "read_tasks.error", "", failure) or_return
	same(s, "read_tasks.count", 1, len(rows)) or_return
	task, parsed := tc.json_parse(rows[0], store.allocator)
	if !parsed {return {}, fail(s, "read_tasks.payload", "valid task", rows[0])}
	pin, found, pin_failure := local.run_workflow_pin(store.path, "w", .Any, store.allocator)
	if !found || pin_failure != "" {return {}, fail(s, "workflow.pin", "registered workflow", pin_failure)}
	pins, err := make(map[string]local.Run_Workflow_Pin, 1, store.allocator)
	if err != nil {return {}, fail(s, "workflow.pin", "allocated map", err)}
	if _, allocation := map_insert(&pins, "w", pin); allocation != nil {
		return {}, fail(s, "workflow.pin", "inserted workflow", allocation)
	}
	return {
		task = "t", workflow = "w", session = "session", attempt = "attempt",
		decision = "start", claim = "owner", credential = CREDENTIAL, launch_token = LAUNCH,
		expected_version = version, ttl_nanos = 60_000_000_000, heartbeat_nanos = 15_000_000_000,
		prepared_task = task, workflows = pins, ticket = 1, mode = .Foreground, report_key = PUBLIC_KEY,
	}, true
}

@(private)
read_task :: proc(store: Store, s: Site) -> (value_out: Snapshot, success: bool) {
	value := read_json(store, s, "SELECT json_array(state,version,fence,payload_json) FROM work_tasks WHERE id='t'") or_return
	if len(value.items) != 4 {return {}, fail(s, "work_tasks", "four columns", value)}
	phase, version, fence, payload := value.items[0], value.items[1], value.items[2], value.items[3]
	v := tc.counter_of(version) or_return
	f := tc.counter_of(fence) or_return
	task := tc.json_parse(payload.text, store.allocator) or_return
	pv, _ := tc.json_get(task, "version")
	pf, _ := tc.json_get(task, "fence")
	same(s, "task.payload.state", phase.text, json_text(task, "state")) or_return
	same(s, "task.payload.version", version.text, pv.text) or_return
	same(s, "task.payload.fence", fence.text, pf.text) or_return
	return {phase = phase.text, version = v, fence = f}, true
}

@(private)
DURABLE_QUERIES :: [?]string{
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(id,intent_id,version,fence,state,payload_json) r FROM work_tasks ORDER BY id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(session_id,attempt_id,task_id,state,generation,launch_phase,superseded_by_fence,payload_json) r FROM work_attempts ORDER BY session_id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(session_id,fence,state,credential_digest,expires_at) r FROM work_leases ORDER BY session_id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(id,task_id,session_id,payload_json) r FROM work_evidence ORDER BY rowid)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(id,task_id,session_id,payload_json) r FROM work_decisions ORDER BY rowid)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(decision_id,payload_json) r FROM work_decision_applications ORDER BY decision_id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(session_id,generation,owner,phase,execution_id) r FROM workflow_session_claims ORDER BY session_id,generation)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(session_id,root_session_id,parent_session_id,header_json) r FROM workflow_runtime_snapshots ORDER BY session_id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(session_id,ordinal,root_session_id,payload_sha256) r FROM workflow_runtime_executions ORDER BY session_id,ordinal)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(root_session_id,sha256,hex(payload)) r FROM workflow_runtime_payloads ORDER BY root_session_id,sha256)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(id,task_id,session_id,payload_json,digest,status) r FROM work_handovers ORDER BY id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(id,task_id,consumed,payload_json) r FROM work_pending_reservations ORDER BY id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(session_id,pending,pending_handover,cancellation_kind) r FROM work_cancellations ORDER BY session_id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(id,task_id,session_id,payload_json) r FROM work_findings ORDER BY id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(root_session_id,parent_sha256,child_sha256) r FROM workflow_runtime_payload_refs ORDER BY root_session_id,parent_sha256,child_sha256)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(invocation_key,root_session_id,payload_sha256,role) r FROM workflow_nested_invocation_refs ORDER BY rowid)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(session_id,attempt_id,owner,settled) r FROM workflow_attempt_proofs ORDER BY session_id,attempt_id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(session_id,terminal_at,outcome) r FROM workflow_inbound_receipt_state ORDER BY session_id)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(parent_session_id,wave_json) r FROM workflow_local_fanout_waves ORDER BY rowid)",
	"SELECT json_group_array(json(r)) FROM (SELECT json_array(child_session_id) r FROM workflow_local_fanout_child_claims ORDER BY child_session_id)",
}

@(private)
Durable_Rows :: [len(DURABLE_QUERIES)]string

@(private)
read_durable_rows :: proc(store: Store, s: Site) -> (value_out: Durable_Rows, success: bool) {
	rows: Durable_Rows
	for sql, i in DURABLE_QUERIES {rows[i] = query(store, s, sql, true) or_return}
	return rows, true
}

@(private)
unchanged :: proc(s: Site, expected, actual: Durable_Rows) -> bool {
	for sql, i in DURABLE_QUERIES {
		if !same(s, fmt.tprintf("durable.rows[%s]", sql), expected[i], actual[i]) {return false}
	}
	return true
}
