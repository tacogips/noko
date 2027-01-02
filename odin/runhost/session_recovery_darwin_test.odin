#+test
#+build darwin
package runhost

// The recovery adapter and the database reconcile over real private SQLite
// files. The definition loader is a fixed offline workflow.

import sc "../sessioncli"
import sm "../sessionmaintenance"
import tc "../taskcommand"
import tr "../taskreconcile"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"

@(private = "file")
DEFINITION :: `{"id":"flow","nodes":[{"id":"a","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"first":"done"}}},{"id":"q","kind":"plugin","pluginId":"noko/handover-request","version":"1","config":{"reason":"userInputRequired","question":{"id":"ok"}}}],"steps":[{"id":"start","nodeId":"a","transitions":[{"toStepId":"ask"}]},{"id":"ask","nodeId":"q"}]}`

@(private = "file")
SCHEMA := [?]cstring {
	"CREATE TABLE workflow_runtime_snapshots (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL)",
	"CREATE TABLE workflow_runtime_executions (session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal))",
	"CREATE TABLE workflow_runtime_payloads (root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256))",
	"CREATE TABLE workflow_execution_owners (session_id TEXT PRIMARY KEY, owner TEXT NOT NULL, workflow_name TEXT NOT NULL)",
}

// The digest of an empty execution list.
@(private = "file")
EMPTY_WITNESS :: "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945"

@(private = "file")
load_fixed :: proc(database, name: string, scope: tc.Scope, allocator: mem.Allocator) -> (definition, payloads: string, found: bool, message: string) {
	return DEFINITION, "{}", name == "flow", ""
}

@(private = "file")
Fixture :: struct {
	directory, database: string,
	db:                  rawptr,
}

@(private = "file")
open_fixture :: proc(t: ^testing.T, a: mem.Allocator) -> (f: Fixture, ok: bool) {
	// The gate points TMPDIR at its private run directory.
	tmp := posix.getenv("TMPDIR")
	if !testing.expect(t, tmp != nil, "TMPDIR must name a private run directory") {return}
	template: [posix.PATH_MAX]u8
	n := copy(template[:], string(tmp))
	copy(template[n:], "/noko-recovery-XXXXXX")
	made := posix.mkdtemp(raw_data(template[:]))
	if !testing.expect(t, made != nil) {return}
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(made, raw_data(resolved[:]))
	if !testing.expect(t, real != nil) {return}
	f.directory = strings.clone(string(real), a)
	f.database = strings.concatenate({f.directory, "/sessions.sqlite"}, a)
	name := strings.clone_to_cstring(f.database, a)
	if !testing.expect(t, sqlite3_open_v2(name, &f.db, 0x2 | 0x4, nil) == 0) {return}
	for statement in SCHEMA {
		if !testing.expect(t, task_write(f.db, statement)) {return}
	}
	testing.expect(t, posix.chmod(name, transmute(posix.mode_t)u16(0o600)) == .OK)
	return f, true
}

@(private = "file")
seed :: proc(t: ^testing.T, f: Fixture, id, status: string) {
	testing.expect(t, task_write(f.db, "INSERT INTO workflow_runtime_snapshots VALUES(?1,?1,NULL,json_object('sessionId',?1,'rootSessionId',?1,'workflowId','flow','status',?2,'createdAt','2026-01-01T00:00:00Z','updatedAt','2026-01-01T00:00:00Z','_rielaExecutionCount',0,'_rielaExecutionWitness',?3))", []Task_Arg{id, status, string(EMPTY_WITNESS)}, 1))
	testing.expect(t, task_write(f.db, "INSERT INTO workflow_execution_owners VALUES(?1,'local:owner','flow')", []Task_Arg{id}, 1))
}

@(private = "file")
observed :: proc(t: ^testing.T, f: Fixture, id: string, a: mem.Allocator) -> string {
	record, reason := session_history_read(f.database, id, false, false, "", a)
	testing.expect_value(t, reason, History_Reason.None)
	testing.expect(t, record.found)
	return record.header_text
}

@(private = "file")
count :: proc(t: ^testing.T, f: Fixture, sql: cstring) -> i64 {
	n, ok := task_count(f.db, sql)
	testing.expect(t, ok)
	return n
}

@(test)
session_recovery_resumes_once_and_fences_stale_requests :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	a := virtual.arena_allocator(&storage)
	f := open_fixture(t, a) or_else Fixture{}
	if f.db == nil {return}
	defer _ = sqlite3_close(f.db)
	seed(t, f, "s", "failed")
	stale := observed(t, f, "s", a)

	request := Recovery_Request{load = load_fixed, database = f.database, id = "s", action = .Resume, observed = stale}
	first := session_recover(request, a)
	testing.expect_value(t, first.code, 5)
	testing.expect_value(t, first.out, "session s is suspended\n")
	testing.expect_value(t, count(t, f, "SELECT count(*) FROM workflow_runtime_executions"), 1)

	// The first bytes are stale now, so nothing runs a second time.
	again := session_recover(request, a)
	testing.expect_value(t, again.code, 1)
	testing.expect_value(t, again.errors, sc.refusal_text(.Refuse_Stale_Revision))
	testing.expect_value(t, count(t, f, "SELECT count(*) FROM workflow_runtime_executions"), 1)

	request.observed = observed(t, f, "s", a)
	request.action, request.input, request.message = .Continue, .Nonempty, `{"answer":true}`
	delivered := session_recover(request, a)
	testing.expect_value(t, delivered.code, 0)
	testing.expect_value(t, delivered.out, `{"accepted":true,"diagnostics":[],"status":"completed"}` + "\n")
	testing.expect_value(t, count(t, f, "SELECT count(*) FROM workflow_runtime_executions"), 2)
	testing.expect_value(t, count(t, f, "SELECT count(*) FROM workflow_runtime_snapshots, json_each(header_json,'$.messages') m WHERE json_extract(m.value,'$.lifecycleStatus')='consumed'"), 1)
}

@(test)
session_recovery_cancels_an_orphan_and_refuses_owned_work :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	a := virtual.arena_allocator(&storage)
	f := open_fixture(t, a) or_else Fixture{}
	if f.db == nil {return}
	defer _ = sqlite3_close(f.db)
	seed(t, f, "orphan", "running")
	seed(t, f, "owned", "running")
	testing.expect(t, task_write(f.db, "CREATE TABLE work_attempts (session_id TEXT)"))
	testing.expect(t, task_write(f.db, "INSERT INTO work_attempts VALUES('owned')", nil, 1))

	request := Recovery_Request{database = f.database, id = "owned", action = .Resume, cancel = true}
	request.observed = observed(t, f, "owned", a)
	refused := session_recover(request, a)
	testing.expect_value(t, refused.errors, sc.refusal_text(.Refuse_Not_Interrupted))
	testing.expect_value(t, observed(t, f, "owned", a), request.observed)

	request.id = "orphan"
	request.observed = observed(t, f, "orphan", a)
	cancelled := session_recover(request, a)
	testing.expect_value(t, cancelled.out, "session orphan is cancelled\n")
	testing.expect_value(t, count(t, f, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id='orphan' AND json_extract(header_json,'$.status')='cancelled'"), 1)
}

@(test)
session_maintenance_sqlite_reconcile_fences_changed_rows :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	a := virtual.arena_allocator(&storage)
	f := open_fixture(t, a) or_else Fixture{}
	if f.db == nil {return}
	defer _ = sqlite3_close(f.db)
	seed(t, f, "s", "running")
	seen, read := maint_stored(f.db, "s", a)
	testing.expect(t, read && seen.present && seen.local)

	m := new(Maint, a)
	m.a, m.args.apply = a, true
	fresh := seen
	fresh.updated = "2026-01-01T00:00:01Z"
	limit, parsed := tr.parse_rfc3339("2026-06-01T00:00:00Z")
	testing.expect(t, parsed)
	stale := sm.sqlite_reconcile_decide(maint_database_facts(m, seen, fresh, limit, false, false))
	testing.expect_value(t, stale.reason, sm.Sqlite_Reconcile_Reason.Changed)
	testing.expect(t, !stale.commit)

	row, ok := maint_database_one(m, f.db, f.database, "s", seen, limit)
	testing.expect(t, ok && row.applied)
	testing.expect_value(t, count(t, f, "SELECT count(*) FROM workflow_runtime_snapshots WHERE json_extract(header_json,'$.status')='failed' AND json_extract(header_json,'$.failureKind')='stalled'"), 1)

	// The same selection is stale after the write.
	repeated, repeated_ok := maint_database_one(m, f.db, f.database, "s", seen, limit)
	testing.expect(t, repeated_ok && !repeated.applied)
	testing.expect_value(t, repeated.reason, "changed")
}
