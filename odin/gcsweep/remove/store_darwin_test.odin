#+test
#+build darwin
package gcsweep_remove

// Synthetic stores only, below `.raven` of the private directory the gate runs
// in. The fault hook is one global, so these tests run on one thread
// (ODIN_TEST_THREADS=1 in check.py).

import gs ".."
import gsl "../local"
import st "../../runstore"
import tr "../../taskreconcile"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"

foreign import gcrm_test_sqlite "../../../vendor/hako/.raven/libhako_sqlite.a"
foreign gcrm_test_sqlite {
	@(private = "file")
	sqlite3_exec :: proc "c" (db: rawptr, sql: cstring, callback, arg: rawptr, error: ^cstring) -> i32 ---
	@(private = "file")
	sqlite3_column_count :: proc "c" (stmt: rawptr) -> i32 ---
	@(private = "file")
	sqlite3_column_blob :: proc "c" (stmt: rawptr, col: i32) -> rawptr ---
	@(private)
	sqlite3_errmsg :: proc "c" (db: rawptr) -> cstring ---
}

// The tables and delete triggers of the Rust store at 3c7ee38
// (noko-store-sqlite session.rs, journal.rs and definition_history.rs,
// noko-work schema.rs), reduced to what retention can touch.
@(private = "file")
SCHEMA :: cstring(`
CREATE TABLE workflow_runtime_snapshots (session_id TEXT PRIMARY KEY, root_session_id TEXT NOT NULL, parent_session_id TEXT, header_json TEXT NOT NULL);
CREATE TABLE workflow_runtime_executions (session_id TEXT NOT NULL, ordinal INTEGER NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, PRIMARY KEY(session_id,ordinal));
CREATE TABLE workflow_runtime_payloads (root_session_id TEXT NOT NULL, sha256 TEXT NOT NULL, payload BLOB NOT NULL, PRIMARY KEY(root_session_id,sha256));
CREATE TABLE workflow_runtime_payload_refs (root_session_id TEXT NOT NULL, parent_sha256 TEXT NOT NULL, child_sha256 TEXT NOT NULL, PRIMARY KEY(root_session_id,parent_sha256,child_sha256));
CREATE TABLE workflow_execution_owners (session_id TEXT PRIMARY KEY, owner TEXT NOT NULL, workflow_name TEXT NOT NULL);
CREATE TABLE workflow_execution_admissions (session_id TEXT PRIMARY KEY NOT NULL REFERENCES workflow_execution_owners(session_id) ON DELETE CASCADE, version INTEGER NOT NULL, admission_json BLOB NOT NULL);
CREATE TABLE workflow_attempt_proofs (session_id TEXT NOT NULL REFERENCES workflow_execution_owners(session_id) ON DELETE CASCADE, attempt_id TEXT NOT NULL, owner TEXT NOT NULL, settled INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(session_id, attempt_id));
CREATE TABLE workflow_execution_routes (session_id TEXT NOT NULL, execution_id TEXT NOT NULL, identity TEXT, PRIMARY KEY(session_id, execution_id));
CREATE TABLE workflow_claim_protocol (session_id TEXT PRIMARY KEY, version INTEGER NOT NULL CHECK(version=1));
CREATE TABLE workflow_session_claims (session_id TEXT NOT NULL, generation TEXT NOT NULL, owner TEXT NOT NULL, phase TEXT NOT NULL CHECK(phase IN ('reserved','active','released')), execution_id TEXT, PRIMARY KEY(session_id,generation));
CREATE TABLE workflow_review_receipts (session_id TEXT NOT NULL, execution_id TEXT NOT NULL, receipt_json TEXT NOT NULL, PRIMARY KEY(session_id, execution_id));
CREATE TABLE workflow_review_stages (session_id TEXT NOT NULL, execution_id TEXT NOT NULL, execution_json TEXT NOT NULL, PRIMARY KEY(session_id, execution_id));
CREATE TRIGGER workflow_claim_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_session_claims WHERE session_id=OLD.session_id; DELETE FROM workflow_claim_protocol WHERE session_id=OLD.session_id; END;
CREATE TRIGGER workflow_execution_owner_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM workflow_execution_owners WHERE session_id=OLD.session_id; END;
CREATE TABLE work_intents (id TEXT PRIMARY KEY, payload_json TEXT NOT NULL);
CREATE TABLE work_tasks (id TEXT PRIMARY KEY, intent_id TEXT NOT NULL REFERENCES work_intents(id), version INTEGER NOT NULL, fence INTEGER NOT NULL, state TEXT NOT NULL, payload_json TEXT NOT NULL);
CREATE TABLE work_attempts (session_id TEXT PRIMARY KEY, task_id TEXT, state TEXT);
CREATE TABLE work_cancellations (session_id TEXT PRIMARY KEY, pending INTEGER NOT NULL DEFAULT 0, pending_handover INTEGER NOT NULL DEFAULT 0);
CREATE TRIGGER workflow_work_cancellation_delete AFTER DELETE ON workflow_runtime_snapshots BEGIN DELETE FROM work_cancellations WHERE session_id=OLD.session_id; END;
CREATE TABLE work_decisions (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES work_tasks(id), session_id TEXT REFERENCES work_attempts(session_id) ON DELETE SET NULL, payload_json TEXT NOT NULL);
CREATE TABLE work_evidence (id TEXT PRIMARY KEY, task_id TEXT NOT NULL REFERENCES work_tasks(id), session_id TEXT REFERENCES work_attempts(session_id) ON DELETE SET NULL, payload_json TEXT NOT NULL);
CREATE TABLE workflow_nested_invocations (invocation_key TEXT PRIMARY KEY, parent_session_id TEXT NOT NULL, child_session_id TEXT NOT NULL, entry_json TEXT NOT NULL);
CREATE TABLE workflow_nested_invocation_refs (invocation_key TEXT NOT NULL, root_session_id TEXT NOT NULL, payload_sha256 TEXT NOT NULL, role TEXT NOT NULL, PRIMARY KEY(invocation_key, role));
CREATE TABLE definition_versions (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
CREATE TABLE definition_pins (session_id TEXT NOT NULL, version_id INTEGER NOT NULL, PRIMARY KEY(session_id, version_id));
CREATE TABLE workflow_loop_baselines (workflow_id TEXT PRIMARY KEY, session_id TEXT NOT NULL, note TEXT);
CREATE TABLE workflow_messages (workflow_execution_id TEXT NOT NULL, payload_json TEXT NOT NULL, artifact_refs_json TEXT NOT NULL, created_at TEXT NOT NULL);
CREATE TABLE workflow_message_payload_index (workflow_execution_id TEXT NOT NULL);
PRAGMA user_version=15;
`)

OLD_TIME :: "2026-01-01T00:00:00Z"
FRESH_TIME :: "2026-02-28T00:00:00Z"

// `root` is canonical. The strings live in the temporary allocator.
Fixture :: struct {
	root, sessions, database, artifacts: string,
}

fixture :: proc() -> Fixture {
	template := [?]u8{'.', 'r', 'a', 'v', 'e', 'n', '/', 'g', 'c', 'd', '.', 'X', 'X', 'X', 'X', 'X', 'X', 0}
	assert(posix.mkdtemp(raw_data(template[:])) != nil)
	root, ok := gsl.canonical_directory(string(cstring(raw_data(template[:]))), context.temp_allocator)
	assert(ok)
	f := Fixture {
		root      = root,
		sessions  = fmt.tprintf("%s/sessions", root),
		database  = fmt.tprintf("%s/sessions/runtime.sqlite", root),
		artifacts = fmt.tprintf("%s/artifacts", root),
	}
	make_directory(f.sessions)
	make_directory(f.artifacts)
	db: Db
	db.allocator = context.temp_allocator
	assert(db_open(&db, f.database, OPEN_READWRITE | 0x4))
	defer db_close(&db)
	assert(sqlite3_exec(db.handle, SCHEMA, nil, nil, nil) == 0)
	return f
}

file_mode :: proc(bits: u16) -> posix.mode_t {
	return transmute(posix.mode_t)bits
}

c_path :: proc(value: string) -> cstring {
	return strings.clone_to_cstring(value, context.temp_allocator)
}

make_directory :: proc(path: string) {
	assert(posix.mkdir(c_path(path), file_mode(0o700)) == .OK)
}

exists :: proc(path: string) -> bool {
	s: posix.stat_t
	return posix.lstat(c_path(path), &s) == .OK
}

// One statement on its own connection.
execute :: proc(f: Fixture, sql: cstring, args: []Arg = nil) {
	db: Db
	db.allocator = context.temp_allocator
	assert(db_open(&db, f.database, OPEN_READWRITE))
	defer db_close(&db)
	ok := run(&db, sql, args)
	fmt.assertf(ok, "fixture statement failed: %v (%v)", sql, sqlite3_errmsg(db.handle))
}

count :: proc(f: Fixture, sql: cstring, args: []Arg = nil) -> i64 {
	db: Db
	db.allocator = context.temp_allocator
	assert(db_open(&db, f.database, OPEN_READWRITE))
	defer db_close(&db)
	n, ok := one_integer(&db, sql, args)
	assert(ok)
	return n
}

header :: proc(id, root, parent, status, updated: string) -> string {
	quoted := "null" if parent == "" else fmt.tprintf("\"%s\"", parent)
	return strings.concatenate(
		{
			`{"sessionId":"`, id, `","rootSessionId":"`, root, `","parentSessionId":`, quoted,
			`,"workflowId":"wf","status":"`, status, `","updatedAt":"`, updated, `"}`,
		},
		context.temp_allocator,
	)
}

add_session :: proc(f: Fixture, id, root, parent, status, updated: string) {
	execute(
		f,
		"INSERT INTO workflow_runtime_snapshots VALUES (?1,?2,NULLIF(?3,''),?4)",
		{id, root, parent, header(id, root, parent, status, updated)},
	)
}

add_payload :: proc(f: Fixture, session, root, sha, payload: string) {
	execute(f, "INSERT INTO workflow_runtime_executions VALUES (?1,1,?2,?3)", {session, root, sha})
	execute(f, "INSERT INTO workflow_runtime_payloads VALUES (?1,?2,CAST(?3 AS BLOB))", {root, sha, payload})
}

add_message :: proc(f: Fixture, session: string) {
	execute(f, `INSERT INTO workflow_messages VALUES (?1,'{"m":1}','[]',?2)`, {session, OLD_TIME})
	execute(f, "INSERT INTO workflow_message_payload_index VALUES (?1)", {session})
}

// The expired family of most tests: `old` and its child `old-c`.
add_old_family :: proc(f: Fixture) {
	add_session(f, "old", "old", "", "completed", OLD_TIME)
	add_session(f, "old-c", "old", "old", "completed", OLD_TIME)
}

// Length-delimited bytes also distinguish NULL, empty text and an empty BLOB.
snapshot_field :: proc(out: ^strings.Builder, kind: i32, data: string) {
	prefix := fmt.tprintf("%d:%d:", kind, len(data))
	n, err := strings.write_string(out, prefix)
	assert(err == nil && n == len(prefix))
	m, data_err := strings.write_string(out, data)
	assert(data_err == nil && m == len(data))
}

snapshot_row :: proc(out: ^strings.Builder, stmt: rawptr) {
	for col in 0 ..< sqlite3_column_count(stmt) {
		kind := sqlite3_column_type(stmt, col)
		data: rawptr
		switch kind {
		case 1, 2, 3: data = sqlite3_column_text(stmt, col)
		case 4: data = sqlite3_column_blob(stmt, col)
		case 5: // NULL
		case: assert(false, "unrecognized SQLite column type")
		}
		n := int(sqlite3_column_bytes(stmt, col))
		assert(n >= 0 && (data != nil || (n == 0 && (kind == 4 || kind == 5))))
		snapshot_field(out, kind, string(([^]u8)(data)[:n]))
	}
}

// Every table, trigger and row, so that any difference shows.
dump :: proc(f: Fixture) -> string {
	db: Db
	db.allocator = context.temp_allocator
	assert(db_open(&db, f.database, OPEN_READWRITE))
	out := strings.builder_make(context.temp_allocator)
	names: [dynamic]string
	names.allocator = context.temp_allocator
	list, ok := prepare_text(&db, "SELECT type,name,tbl_name,rootpage,sql FROM sqlite_master ORDER BY name")
	assert(ok)
	rc := sqlite3_step(list)
	for rc == STEP_ROW {
		kind, kind_ok := column_view(list, 0)
		assert(kind_ok)
		if kind == "table" {
			owned, copied := column_clone(list, 1, context.temp_allocator)
			assert(copied)
			_, err := append(&names, owned)
			assert(err == nil)
		}
		snapshot_row(&out, list)
		rc = sqlite3_step(list)
	}
	assert(rc == STEP_DONE && sqlite3_finalize(list) == 0)
	for name in names {
		snapshot_field(&out, 0, name)
		quoted := fmt.ctprintf("SELECT rowid,* FROM \"%s\" ORDER BY rowid", name)
		stmt, prepared := prepare_text(&db, quoted)
		assert(prepared)
		step := sqlite3_step(stmt)
		for step == STEP_ROW {
			snapshot_row(&out, stmt)
			step = sqlite3_step(stmt)
		}
		assert(step == STEP_DONE && sqlite3_finalize(stmt) == 0)
	}
	assert(sqlite3_close(db.handle) == 0)
	return strings.to_string(out)
}

snapshot_tree :: proc(out: ^strings.Builder, dir: i32) {
	budget := 4096
	names, ok := gsl.list_names(dir, "fixture artifacts", &budget, context.temp_allocator)
	assert(ok)
	for name in names {
		st, err := gsl.stat_at(dir, name)
		assert(err == 0)
		snapshot_field(out, 0, name)
		snapshot_field(out, 0, fmt.tprintf("%v", st))
		child := gsl.open_checked(dir, name, st) if gsl.kind_of(st) == .Directory else
			i32(posix.openat(posix.FD(dir), c_path(name), {.NOFOLLOW, .CLOEXEC}))
		assert(child >= 0)
		if gsl.kind_of(st) == .Directory {
			snapshot_tree(out, child)
		} else {
			assert(gsl.kind_of(st) == .Regular && u64(st.size) <= u64(max(int)))
			data, alloc_err := make([]byte, int(st.size), context.temp_allocator)
			assert(alloc_err == nil)
			for filled := 0; filled < len(data); {
				n := posix.read(posix.FD(child), raw_data(data[filled:]), uint(len(data)) - uint(filled))
				if n < 0 && gcrm_errno()^ == EINTR {continue}
				assert(n > 0)
				filled += int(n)
			}
			snapshot_field(out, 0, string(data))
		}
		assert(posix.close(posix.FD(child)) == .OK)
	}
	snapshot_field(out, 0, "")
}

artifact_snapshot :: proc(f: Fixture) -> string {
	out := strings.builder_make(context.temp_allocator)
	dir := posix.open(c_path(f.artifacts), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	assert(dir >= 0)
	snapshot_tree(&out, i32(dir))
	assert(posix.close(dir) == .OK)
	return strings.to_string(out)
}

seed_preserved_artifacts :: proc(f: Fixture) {
	for id in ([]string{"old", "old-c", "unrelated"}) {
		path := fmt.tprintf("%s/%s", f.artifacts, id)
		make_directory(path)
		write_file(fmt.tprintf("%s/%s", path, MARKER_NAME), marker(id, f.sessions))
		write_file(fmt.tprintf("%s/result", path), "result\x00bytes")
		make_directory(fmt.tprintf("%s/empty", path))
	}
}

test_now :: proc() -> tr.Instant {
	now, ok := tr.parse_rfc3339("2026-03-01T00:00:00Z")
	assert(ok)
	return now
}

// Results older than 30 days; messages follow their session.
request :: proc(f: Fixture) -> Store_Request {
	return {
		database       = f.database,
		artifact_root  = f.artifacts,
		default_layout = true,
		mode           = .Apply,
		results        = {has_age = true, age_days = 30},
		now            = test_now(),
	}
}

apply :: proc(r: Store_Request) -> gs.Store_Run {
	return run_store(r, context.temp_allocator)
}

// The reason listed for one root, `.None` when it is not listed.
reason_of :: proc(families: []gs.Protected_Family, root: string) -> gs.Reason {
	for family in families {
		if family.root == root {return family.reason}
	}
	return .None
}

stored :: proc(f: Fixture, id: string) -> i64 {
	return count(f, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id=?1", {id})
}

when FAULTS {
	// The statement or stop a fault test asks for. One thread, see the file head.
	Armed :: struct {
		point:   Fault_Point,
		fixture: Fixture,
		act:     proc(f: Fixture),
		stop:    bool,
		ran:     int,
		capture: bool,
		verify: proc(f: Fixture),
		store, artifacts: string,
	}

	armed: Armed

	inject :: proc(point: Fault_Point, name: string) -> bool {
		if point != armed.point {return true}
		armed.ran += 1
		if armed.act != nil {
			act := armed.act
			armed.act = nil
			act(armed.fixture)
			if armed.capture {
				if armed.verify != nil {armed.verify(armed.fixture)}
				armed.store = dump(armed.fixture)
				armed.artifacts = artifact_snapshot(armed.fixture)
			}
		}
		return !armed.stop
	}
}

@(test)
an_expired_family_is_deleted_and_nothing_else :: proc(t: ^testing.T) {
	a_preview_uri_is_whole_or_refused(t)
	f := fixture()
	add_old_family(f)
	add_session(f, "new", "new", "", "completed", FRESH_TIME)
	add_session(f, "run", "run", "", "running", OLD_TIME)
	add_payload(f, "old", "old", "a", "AAAA")
	add_payload(f, "old-c", "old", "b", "BBBBBB")
	// Reached only through the payload of `a`.
	execute(f, "INSERT INTO workflow_runtime_payloads VALUES ('old','c',CAST('CC' AS BLOB))")
	execute(f, "INSERT INTO workflow_runtime_payload_refs VALUES ('old','a','c')")
	add_payload(f, "new", "new", "n", "NNNNNNNN")
	add_message(f, "old-c")
	add_message(f, "new")
	execute(f, "INSERT INTO work_intents VALUES ('i1','{}')")
	execute(f, "INSERT INTO work_tasks VALUES ('t1','i1',1,1,'succeeded','{}')")
	execute(f, "INSERT INTO work_attempts VALUES ('old','t1','terminal')")
	execute(f, "INSERT INTO work_decisions VALUES ('d1','t1','old','{}')")
	execute(f, "INSERT INTO work_evidence VALUES ('e1','t1','old','{}')")
	execute(f, "INSERT INTO definition_versions VALUES (1,'wf')")
	execute(f, "INSERT INTO workflow_session_claims VALUES ('old','1','me','released',NULL)")
	execute(f, "INSERT INTO workflow_claim_protocol VALUES ('old',1)")
	execute(f, "INSERT INTO workflow_execution_owners VALUES ('old','me','wf')")
	execute(f, "INSERT INTO workflow_execution_admissions VALUES ('old',1,CAST('{}' AS BLOB))")
	execute(f, "INSERT INTO workflow_attempt_proofs VALUES ('old','1','me',1)")
	execute(f, "INSERT INTO workflow_execution_routes VALUES ('old-c','x',NULL)")
	execute(f, "INSERT INTO workflow_review_receipts VALUES ('old','x','{}')")
	execute(f, "INSERT INTO workflow_review_stages VALUES ('old-c','x','{}')")
	execute(f, "INSERT INTO work_cancellations VALUES ('old-c',0,0)")
	execute(f, "INSERT INTO workflow_nested_invocations VALUES ('k1','old','old-c','{}')")
	execute(f, "INSERT INTO workflow_nested_invocation_refs VALUES ('k1','old','a','input')")

	// Literal header and payload lengths of the two members.
	expected := u64(len(header("old", "old", "", "completed", OLD_TIME)))
	expected += u64(len(header("old-c", "old", "old", "completed", OLD_TIME)))
	expected += 4 + 6

	out := apply(request(f))
	testing.expect_value(t, out.state, gs.Store_State.Done)
	testing.expect_value(t, out.results.removed_count, u64(1))
	testing.expect_value(t, out.results.removed_bytes, expected)
	// `{"m":1}` and `[]`.
	testing.expect_value(t, out.followed_bytes, u64(9))
	testing.expect_value(t, out.results.protected_families, u64(1))
	testing.expect_value(t, out.results.pending, u64(0))
	testing.expect_value(t, len(out.skipped), 0)

	gone := [?]cstring {
		"SELECT count(*) FROM workflow_runtime_snapshots WHERE root_session_id='old'",
		"SELECT count(*) FROM workflow_runtime_executions WHERE root_session_id='old'",
		"SELECT count(*) FROM workflow_runtime_payloads WHERE root_session_id='old'",
		"SELECT count(*) FROM workflow_runtime_payload_refs WHERE root_session_id='old'",
		"SELECT count(*) FROM workflow_messages WHERE workflow_execution_id LIKE 'old%'",
		"SELECT count(*) FROM workflow_message_payload_index WHERE workflow_execution_id LIKE 'old%'",
		"SELECT count(*) FROM work_attempts",
		"SELECT count(*) FROM work_cancellations",
		"SELECT count(*) FROM workflow_session_claims",
		"SELECT count(*) FROM workflow_claim_protocol",
		"SELECT count(*) FROM workflow_execution_owners",
		"SELECT count(*) FROM workflow_execution_admissions",
		"SELECT count(*) FROM workflow_attempt_proofs",
		"SELECT count(*) FROM workflow_execution_routes",
		"SELECT count(*) FROM workflow_review_receipts",
		"SELECT count(*) FROM workflow_review_stages",
		"SELECT count(*) FROM workflow_nested_invocations",
		"SELECT count(*) FROM workflow_nested_invocation_refs",
	}
	for sql in gone {
		testing.expectf(t, count(f, sql) == 0, "rows left: %v", sql)
	}
	testing.expect_value(t, count(f, "SELECT count(*) FROM session_retention_tombstones WHERE cleanup_pending=0 AND session_id IN ('old','old-c')"), i64(2))
	testing.expect_value(t, count(f, "SELECT count(*) FROM session_retention_tombstones"), i64(2))
	testing.expect_value(t, stored(f, "new"), i64(1))
	testing.expect_value(t, stored(f, "run"), i64(1))
	testing.expect_value(t, count(f, "SELECT count(*) FROM workflow_runtime_payloads WHERE root_session_id='new'"), i64(1))
	testing.expect_value(t, count(f, "SELECT count(*) FROM workflow_messages WHERE workflow_execution_id='new'"), i64(1))
	testing.expect_value(t, count(f, "SELECT count(*) FROM work_tasks"), i64(1))
	testing.expect_value(t, count(f, "SELECT count(*) FROM work_evidence WHERE session_id IS NULL"), i64(1))
	testing.expect_value(t, count(f, "SELECT count(*) FROM work_decisions WHERE session_id IS NULL"), i64(1))
	testing.expect_value(t, count(f, "SELECT count(*) FROM definition_versions"), i64(1))
	for name in ([2]string{"old", "old-c"}) {
		testing.expect(t, exists(fmt.tprintf("%s/.noko/session-locks/%s.lock", f.sessions, name)))
	}
}

@(test)
every_protection_keeps_all_rows :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		reason: gs.Reason,
		act:    proc(f: Fixture),
	}
	// In every case only the child, or a link of the child, carries the hazard.
	cases := [?]Case {
		{"running child", .Nonterminal_Or_Conflicting_Status, proc(f: Fixture) {
			execute(f, "UPDATE workflow_runtime_snapshots SET header_json=replace(header_json,'completed','running') WHERE session_id='old-c'")
		}},
		{"unknown status", .Nonterminal_Or_Conflicting_Status, proc(f: Fixture) {
			execute(f, "UPDATE workflow_runtime_snapshots SET header_json=replace(header_json,'completed','later') WHERE session_id='old-c'")
		}},
		{"live claim", .Concurrency_Lease, proc(f: Fixture) {
			execute(f, "INSERT INTO workflow_session_claims VALUES ('old-c','1','me','active',NULL)")
		}},
		{"unfinished attempt", .External_Runtime_Ownership, proc(f: Fixture) {
			execute(f, "INSERT INTO work_intents VALUES ('i1','{}')")
			execute(f, "INSERT INTO work_tasks VALUES ('t1','i1',1,1,'succeeded','{}')")
			execute(f, "INSERT INTO work_attempts VALUES ('old-c','t1','running')")
		}},
		{"unfinished task", .External_Runtime_Ownership, proc(f: Fixture) {
			execute(f, "INSERT INTO work_intents VALUES ('i1','{}')")
			execute(f, "INSERT INTO work_tasks VALUES ('t1','i1',1,1,'running','{}')")
			execute(f, "INSERT INTO work_attempts VALUES ('old-c','t1','terminal')")
		}},
		{"pending handover", .Pending_Handover, proc(f: Fixture) {
			execute(f, "INSERT INTO work_cancellations VALUES ('old-c',0,1)")
		}},
		{"definition pin", .Pinned, proc(f: Fixture) {
			execute(f, "INSERT INTO definition_pins VALUES ('old-c',1)")
		}},
		{"loop baseline", .Pinned, proc(f: Fixture) {
			execute(f, "INSERT INTO workflow_loop_baselines VALUES ('wf','old-c',NULL)")
		}},
		{"link out of the family", .Pinned, proc(f: Fixture) {
			add_session(f, "other", "other", "", "completed", FRESH_TIME)
			execute(f, "INSERT INTO workflow_nested_invocations VALUES ('k1','old-c','other','{}')")
		}},
		{"missing parent", .Unresolved_Lineage, proc(f: Fixture) {
			execute(
				f,
				"UPDATE workflow_runtime_snapshots SET parent_session_id='ghost', header_json=?1 WHERE session_id='old-c'",
				{header("old-c", "old", "ghost", "completed", OLD_TIME)},
			)
		}},
		{"header disagrees with its columns", .Unresolved_Lineage, proc(f: Fixture) {
			execute(f, "UPDATE workflow_runtime_snapshots SET header_json=?1 WHERE session_id='old-c'", {header("old-c", "old", "elsewhere", "completed", OLD_TIME)})
		}},
	}
	for c in cases {
		f := fixture()
		add_old_family(f)
		c.act(f)
		before := dump(f)
		out := apply(request(f))
		testing.expectf(t, out.state == .Done, "%s: state %v", c.name, out.state)
		testing.expectf(t, out.results.removed_count == 0, "%s: removed", c.name)
		testing.expectf(t, reason_of(out.results.families, "old") == c.reason, "%s: %v", c.name, out.results.families)
		testing.expectf(t, dump(f) == before, "%s: the store changed", c.name)
	}
}

@(test)
a_change_after_planning_is_refused :: proc(t: ^testing.T) {
	when !FAULTS {
		testing.fail_now(t, "build the deletion tests with GCDELETE_FAULTS")
	} else {
		cases := [?]proc(f: Fixture) {
			proc(f: Fixture) {
				execute(f, "INSERT INTO workflow_session_claims VALUES ('old-c','1','me','active',NULL)")
			},
			proc(f: Fixture) {
				execute(f, "UPDATE workflow_runtime_snapshots SET header_json=replace(header_json,'completed','running') WHERE session_id='old-c'")
			},
			proc(f: Fixture) {
				add_session(f, "old-d", "old", "old", "completed", OLD_TIME)
			},
			proc(f: Fixture) {
				execute(f, "UPDATE workflow_runtime_snapshots SET header_json=replace(header_json,'2026-01-01','2026-01-02') WHERE session_id='old-c'")
			},
			proc(f: Fixture) {
				execute(f, "INSERT INTO definition_pins VALUES ('old-c',1)")
			},
		}
		fault_hook = inject
		defer fault_hook = nil
		for act, i in cases {
			f := fixture()
			add_old_family(f)
			seed_preserved_artifacts(f)
			armed = {point = .Before_Begin, fixture = f, act = act, capture = i == 2,
				verify = proc(seen: Fixture) {
					assert(count(seen, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id='old-d' AND root_session_id='old' AND parent_session_id='old' AND header_json=?1",
						{header("old-d", "old", "old", "completed", OLD_TIME)}) == 1)
				},
			}
			out := apply(request(f))
			if i == 2 {
				testing.expect(t, stored(f, "old-d") == 1, "injected member missing")
				testing.expect(t, dump(f) == armed.store, "post-injection member snapshot changed")
				testing.expect(t, artifact_snapshot(f) == armed.artifacts, "post-injection artifacts changed")
			}
			testing.expectf(t, armed.ran == 1 && armed.act == nil, "case %d: the fault did not run", i)
			testing.expectf(t, out.state == .Done, "case %d: state %v", i, out.state)
			testing.expectf(t, out.results.changed == 1, "case %d: changed %d", i, out.results.changed)
			testing.expectf(t, out.results.removed_count == 0, "case %d: removed", i)
			testing.expectf(t, reason_of(out.results.families, "old") == .Changed_During_Admission, "case %d: reason", i)
			testing.expectf(t, stored(f, "old") == 1 && stored(f, "old-c") == 1, "case %d: rows are gone", i)
			testing.expectf(t, count(f, "SELECT count(*) FROM sqlite_master WHERE name='session_retention_tombstones'") == 0, "case %d: the refused transaction left its tables", i)
		}
	}
}

@(test)
a_held_session_lock_keeps_the_family :: proc(t: ^testing.T) {
	f := fixture()
	add_old_family(f)
	add_session(f, "other", "other", "", "completed", "2026-01-02T00:00:00Z")
	make_directory(fmt.tprintf("%s/.noko", f.sessions))
	make_directory(fmt.tprintf("%s/.noko/session-locks", f.sessions))
	path := c_path(fmt.tprintf("%s/.noko/session-locks/old-c.lock", f.sessions))
	held := i32(posix.open(path, {.CREAT, .RDWR}, file_mode(0o600)))
	assert(held >= 0)
	defer gsl.close_fd(held)
	assert(gcrm_flock(held, LOCK_EX_NB) == 0)

	out := apply(request(f))
	testing.expect_value(t, out.state, gs.Store_State.Done)
	testing.expect_value(t, out.results.locked, u64(1))
	testing.expect_value(t, out.results.removed_count, u64(1))
	testing.expect_value(t, reason_of(out.results.families, "old"), gs.Reason.Execution_Locked)
	testing.expect_value(t, stored(f, "old"), i64(1))
	testing.expect_value(t, stored(f, "old-c"), i64(1))
	testing.expect_value(t, stored(f, "other"), i64(0))
}

// The bytes and inode of the database name, following no link.
@(private = "file")
identity :: proc(f: Fixture) -> (string, u64) {
	s: posix.stat_t
	assert(posix.lstat(c_path(f.database), &s) == .OK)
	fd := posix.open(c_path(f.database), {})
	assert(fd >= 0)
	defer posix.close(fd)
	data := make([]u8, 1 << 20, context.temp_allocator)
	total := 0
	for {
		n := posix.read(fd, raw_data(data[total:]), uint(1 << 20 - total))
		if n <= 0 {break}
		total += int(n)
	}
	return string(data[:total]), u64(s.st_ino)
}

@(test)
unknown_stores_are_refused :: proc(t: ^testing.T) {
	Case :: struct {
		name: string,
		act:  proc(f: Fixture),
	}
	cases := [?]Case {
		{"older generation", proc(f: Fixture) {execute(f, "PRAGMA user_version=12")}},
		{"newer generation", proc(f: Fixture) {execute(f, "PRAGMA user_version=16")}},
		{"legacy column", proc(f: Fixture) {execute(f, "ALTER TABLE workflow_runtime_snapshots ADD COLUMN workflow_execution_id TEXT")}},
		{"claims without phase", proc(f: Fixture) {execute(f, "ALTER TABLE workflow_session_claims RENAME COLUMN phase TO stage")}},
		{"not a database", proc(f: Fixture) {
			fd := posix.open(c_path(f.database), {.WRONLY, .TRUNC})
			assert(fd >= 0)
			text := "not a database, and long enough to hold a whole header of one hundred bytes of plain text here......"
			assert(posix.write(fd, raw_data(text), uint(len(text))) == len(text))
			posix.close(fd)
		}},
		{"linked database", proc(f: Fixture) {
			real := c_path(fmt.tprintf("%s/real.sqlite", f.sessions))
			assert(posix.rename(c_path(f.database), real) == 0)
			assert(posix.symlink(real, c_path(f.database)) == .OK)
		}},
		{"second hard link", proc(f: Fixture) {
			assert(posix.link(c_path(f.database), c_path(fmt.tprintf("%s/other.sqlite", f.sessions))) == .OK)
		}},
	}
	for c in cases {
		f := fixture()
		add_old_family(f)
		c.act(f)
		bytes: string
		inode: u64
		if c.name != "linked database" {bytes, inode = identity(f)}
		out := apply(request(f))
		testing.expectf(t, out.state == .Unsupported, "%s: state %v", c.name, out.state)
		testing.expectf(t, out.results.removed_count == 0, "%s: removed", c.name)
		if c.name != "linked database" {
			after, after_inode := identity(f)
			testing.expectf(t, after == bytes && after_inode == inode, "%s: the file changed", c.name)
		}
	}
	// A link is left as it is.
	f := fixture()
	add_old_family(f)
	real := c_path(fmt.tprintf("%s/real.sqlite", f.sessions))
	assert(posix.rename(c_path(f.database), real) == 0)
	assert(posix.symlink(real, c_path(f.database)) == .OK)
	_ = apply(request(f))
	s: posix.stat_t
	assert(posix.lstat(c_path(f.database), &s) == .OK)
	testing.expect(t, posix.S_ISLNK(s.st_mode))

	// Another owner of the store.
	g := fixture()
	add_old_family(g)
	directory := i32(posix.open(c_path(g.sessions), {.DIRECTORY}))
	assert(directory >= 0)
	defer gsl.close_fd(directory)
	stat, stated := gsl.stat_fd(directory)
	assert(stated)
	owner: st.Owner
	token, status := st.acquire(&owner, directory, stat.dev, stat.ino)
	assert(status.reason == .None)
	defer _ = st.close(&owner, token)
	before := dump(g)
	out := apply(request(g))
	testing.expect_value(t, out.state, gs.Store_State.Busy)
	testing.expect_value(t, dump(g), before)
}

@(test)
a_crash_before_commit_deletes_nothing :: proc(t: ^testing.T) {
	when !FAULTS {
		testing.fail_now(t, "build the deletion tests with GCDELETE_FAULTS")
	} else {
		f := fixture()
		add_old_family(f)
		add_payload(f, "old", "old", "a", "AAAA")
		add_message(f, "old")
		before := dump(f)
		armed = {point = .Before_Commit, fixture = f, stop = true}
		fault_hook = inject
		defer fault_hook = nil
		out := apply(request(f))
		testing.expect_value(t, armed.ran, 1)
		testing.expect_value(t, out.state, gs.Store_State.Failed)
		testing.expect_value(t, out.results.removed_count, u64(0))
		testing.expect_value(t, dump(f), before)

		fault_hook = nil
		again := apply(request(f))
		testing.expect_value(t, again.state, gs.Store_State.Done)
		testing.expect_value(t, again.results.removed_count, u64(1))
		testing.expect_value(t, stored(f, "old"), i64(0))
	}
}

@(test)
a_crash_after_commit_is_finished_by_the_next_run :: proc(t: ^testing.T) {
	when !FAULTS {
		testing.fail_now(t, "build the deletion tests with GCDELETE_FAULTS")
	} else {
		replay_deletion_witnesses(t)
		f := fixture()
		add_old_family(f)
		directory := fmt.tprintf("%s/old", f.artifacts)
		make_directory(directory)
		armed = {point = .After_Commit, fixture = f, stop = true}
		fault_hook = inject
		defer fault_hook = nil
		out := apply(request(f))
		testing.expect_value(t, armed.ran, 1)
		testing.expect_value(t, out.state, gs.Store_State.Failed)
		testing.expect_value(t, out.results.removed_count, u64(1))
		testing.expect(t, exists(directory))
		testing.expect_value(t, count(f, "SELECT count(*) FROM session_retention_tombstones WHERE cleanup_pending=1"), i64(2))

		fault_hook = nil
		again := apply(request(f))
		testing.expect_value(t, again.state, gs.Store_State.Done)
		testing.expect_value(t, again.results.removed_count, u64(0))
		testing.expect_value(t, again.results.pending, u64(0))
		testing.expect(t, !exists(directory))
		testing.expect_value(t, count(f, "SELECT count(*) FROM session_retention_tombstones WHERE cleanup_pending=1"), i64(0))
		for queued in ([3]int{500, 501, 1200}) {a_long_pending_queue_is_paged(t, queued)}
		check_candidate_storage(t, 512, 0, false)
		check_candidate_storage(t, 517, 80, false)
		check_candidate_storage(t, 1200, 10, true)
		for blob in ([2]bool{false, true}) {a_non_text_pending_id_stops_before_cleanup(t, blob)}
		other_rows_do_not_stop_a_pending_walk(t)
	}
}

// Named outside the fault build's block, which alone uses it.
@(private = "file")
Family_Arena :: virtual.Arena

when FAULTS {
	// `queued` cleanups of absent trees, behind one kept and one stored row that
	// sort before them and cost no attempt. An expired session tells whether a run
	// spent its whole results budget on the queue.
	@(private = "file")
	a_long_pending_queue_is_paged :: proc(t: ^testing.T, queued: int) {
		CHARGE :: 7
		f := fixture()
		execute(f, CREATE_TOMBSTONES)
		execute(f, CREATE_MESSAGE_TOMBSTONES)
		execute(
			f,
			"INSERT INTO session_retention_tombstones WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i+1<?1) SELECT printf('p%05d',i),'wf','p','t',?2,'',7,1 FROM n",
			{i64(queued), f.artifacts},
		)
		for id in ([2]string{"a-kept", "a-stored"}) {
			execute(f, "INSERT INTO session_retention_tombstones VALUES (?1,'wf','p','t',?2,'',7,1)", {id, f.artifacts})
		}
		add_session(f, "a-stored", "a-stored", "", "completed", FRESH_TIME)
		add_session(f, "expired", "expired", "", "completed", OLD_TIME)
		kept := fmt.tprintf("%s/a-kept", f.artifacts)
		make_directory(kept)
		marker := fmt.tprintf("%s/%s", kept, MARKER_NAME)
		fd := posix.open(c_path(marker), {.WRONLY, .CREAT, .EXCL}, file_mode(0o600))
		assert(fd >= 0)
		owner := `{"version":1,"sessionId":"a-kept","sessionStore":"/somewhere/else"}`
		assert(posix.write(fd, raw_data(owner), uint(len(owner))) == len(owner))
		posix.close(fd)

		// The preview takes the same attempts from the results budget.
		pending_page_peak = 0
		spent, counted := preview_walk(t, f, request(f))
		testing.expect(t, counted)
		testing.expectf(t, spent == min(queued, 500), "%d queued: preview spends %d", queued, spent)
		testing.expectf(t, pending_page_peak == PENDING_PAGE, "%d queued: %d records held", queued, pending_page_peak)

		left := queued
		retired := false
		for round in 0 ..< 4 {
			attempts := min(left, 500)
			left -= attempts
			pending_page_peak = 0
			out := apply(request(f))
			testing.expectf(t, out.state == .Done, "%d queued, run %d: %v", queued, round, out.state)
			testing.expectf(t, pending_page_peak <= PENDING_PAGE, "%d queued: %d records held", queued, pending_page_peak)
			// The expired session goes in the first run that leaves budget.
			removes := !retired && attempts < 500
			retired |= removes
			testing.expectf(t, out.results.removed_count == (1 if removes else 0), "%d queued, run %d: removed %d", queued, round, out.results.removed_count)
			testing.expectf(t, out.results.work_limit_reached == !retired, "%d queued, run %d: work limit", queued, round)
			testing.expectf(t, out.results.pending == u64(left + 2), "%d queued, run %d: %d pending", queued, round, out.results.pending)
			testing.expect_value(t, count(f, "SELECT coalesce(sum(payload_bytes),0) FROM session_retention_tombstones WHERE cleanup_pending=1"), i64((left + 2) * CHARGE))
		}
		testing.expect(t, retired && left == 0)
		testing.expect(t, exists(marker), "the kept tree changed")
	}

	@(private = "file")
	cursor_sample: ^virtual.Arena
	@(private = "file")
	candidate_peak: uint

	@(private = "file")
	sample_candidates :: proc(walk: ^Pending_Walk) {
		candidate_peak = max(candidate_peak, virtual.arena_total_used(&walk.page) +
			virtual.arena_total_used(cursor_sample))
	}

	@(private = "file")
	check_candidate_storage :: proc(t: ^testing.T, queued, width: int, growing: bool) {
		f := fixture()
		execute(f, CREATE_TOMBSTONES)
		execute(f, "INSERT INTO session_retention_tombstones WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM n WHERE i+1<?1) SELECT printf('p%05d',i)||replace(hex(zeroblob(?3+CASE WHEN ?4 THEN i/64 ELSE 0 END)),'00','x'),'wf','p','t',?2,'',7,1 FROM n",
			{i64(queued), f.artifacts, i64(width), i64(1 if growing else 0)})
		w := Writer{directory = -1}
		defer writer_end(&w)
		w.db.allocator = context.temp_allocator
		if !testing.expect(t, db_open(&w.db, f.database, OPEN_READWRITE)) {return}
		cursor, reference: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&cursor) == nil) {return}
		defer virtual.arena_destroy(&cursor)
		if !testing.expect(t, virtual.arena_init_growing(&reference) == nil) {return}
		defer virtual.arena_destroy(&reference)
		p := Pass{r = request(f), w = &w, scratch = virtual.arena_allocator(&cursor)}
		walk: Pending_Walk
		if !testing.expect(t, pending_begin(&p, &walk)) {return}
		defer pending_end(&walk)
		cursor_sample, candidate_peak = &cursor, 0
		pending_before_reset = sample_candidates
		defer {
			pending_before_reset = nil
			cursor_sample = nil
		}
		ref_cursor: [dynamic]u8
		ref_cursor.allocator = virtual.arena_allocator(&reference)
		widest := 6 + width + ((queued - 1) / PENDING_PAGE if growing else 0)
		page_capacity := uint(PENDING_PAGE * (size_of(string) + widest))
		first_excess := -1
		for i in 0 ..< queued {
			id, more, ok := pending_next(&p, &walk)
			sample_candidates(&walk)
			if !testing.expectf(t, ok && more, "pending walk stopped at %d of %d", i, queued) {return}
			extra := width + (i / PENDING_PAGE if growing else 0)
			prefix := fmt.tprintf("p%05d", i)
			if !testing.expectf(t, len(id) == len(prefix) + extra && strings.has_prefix(id, prefix),
				"pending walk row %d: %q", i, id) {return}
			for j in len(prefix) ..< len(id) {
				if !testing.expect(t, id[j] == 'x') {return}
			}
			bound := page_capacity + virtual.arena_total_used(&reference)
			if first_excess < 0 && candidate_peak > bound {first_excess = i}
			if (i + 1) % PENDING_PAGE == 0 {
				clear(&ref_cursor)
				n, err := append(&ref_cursor, id)
				if !testing.expect(t, err == nil && n == len(id)) {return}
			}
		}
		for _ in 0 ..< 2 {
			_, more, ok := pending_next(&p, &walk)
			sample_candidates(&walk)
			testing.expect(t, ok && !more, "pending walk must remain at end")
		}
		bound := page_capacity + virtual.arena_total_used(&reference)
		if first_excess < 0 && candidate_peak > bound {first_excess = queued}
		testing.expectf(t, first_excess < 0,
			"pending candidate storage: peak %d bytes, final bound %d, first excess at row %d of %d",
			candidate_peak, bound, first_excess, queued)
	}

	// The walk of a preview alone, without the category pass and the final
	// listing. `counted` is false when the store or the queue is refused.
	preview_walk :: proc(t: ^testing.T, f: Fixture, r: Store_Request) -> (spent: int, counted: bool) {
		w := Writer{directory = -1}
		defer writer_end(&w)
		w.db.allocator = context.temp_allocator
		if !testing.expect(t, db_open(&w.db, f.database, OPEN_READWRITE)) {return}
		schema, admitted := admit_schema(&w.db)
		if !testing.expect(t, admitted) {return}
		family: Family_Arena
		if !testing.expect(t, virtual.arena_init_growing(&family) == nil) {return}
		defer virtual.arena_destroy(&family)
		preview := r
		preview.mode = .Preview
		// lifetime: the pass borrows `w` and `family` of this procedure.
		p := Pass{r = preview, w = &w, schema = schema, scratch = context.temp_allocator, family = &family, store_dir = f.sessions}
		return pending_attempts(&p)
	}
}

@(test)
a_retired_session_cannot_be_written_again :: proc(t: ^testing.T) {
	f := fixture()
	add_old_family(f)
	out := apply(request(f))
	testing.expect_value(t, out.results.removed_count, u64(1))
	db: Db
	db.allocator = context.temp_allocator
	assert(db_open(&db, f.database, OPEN_READWRITE))
	defer db_close(&db)
	writes := [?]cstring {
		"INSERT INTO workflow_runtime_snapshots VALUES ('old','old',NULL,'{}')",
		"INSERT INTO workflow_runtime_snapshots VALUES ('late','old','old','{}')",
		"INSERT INTO workflow_runtime_executions VALUES ('old',1,'old','a')",
		"INSERT INTO workflow_messages VALUES ('old-c','{}','[]','2026-03-01T00:00:00Z')",
	}
	for sql in writes {
		testing.expectf(t, !run(&db, sql), "accepted: %v", sql)
		message := string(sqlite3_errmsg(db.handle))
		testing.expectf(t, message == "session payloads expired under terminal retention", "%v gave %s", sql, message)
	}
}

@(test)
independent_messages_are_retired_alone :: proc(t: ^testing.T) {
	f := fixture()
	add_session(f, "old", "old", "", "completed", OLD_TIME)
	add_message(f, "old")
	r := request(f)
	r.results = {keep_forever = true}
	r.messages = {has_age = true, age_days = 1}
	r.independent = true
	out := apply(r)
	testing.expect_value(t, out.state, gs.Store_State.Done)
	testing.expect_value(t, out.messages.removed_count, u64(1))
	testing.expect_value(t, out.messages.removed_bytes, u64(9))
	testing.expect_value(t, out.messages.orphans, u64(0))
	testing.expect_value(t, stored(f, "old"), i64(1))
	testing.expect_value(t, count(f, "SELECT count(*) FROM workflow_messages"), i64(0))
	testing.expect_value(t, count(f, "SELECT count(*) FROM workflow_message_payload_index"), i64(0))
	testing.expect_value(t, count(f, "SELECT count(*) FROM session_message_retention_tombstones WHERE session_id='old'"), i64(1))

	// Results go first and leave the messages that have their own policy.
	g := fixture()
	add_session(g, "old", "old", "", "completed", OLD_TIME)
	add_message(g, "old")
	results := request(g)
	results.messages = {keep_forever = true}
	results.independent = true
	first := apply(results)
	testing.expect_value(t, first.results.removed_count, u64(1))
	testing.expect_value(t, first.followed_bytes, u64(0))
	testing.expect_value(t, count(g, "SELECT count(*) FROM workflow_messages"), i64(1))

	messages := request(g)
	messages.results = {keep_forever = true}
	messages.messages = {has_age = true, age_days = 1}
	messages.independent = true
	second := apply(messages)
	testing.expect_value(t, second.state, gs.Store_State.Done)
	testing.expect_value(t, second.messages.removed_count, u64(1))
	testing.expect_value(t, second.messages.orphans, u64(1))
	testing.expect_value(t, count(g, "SELECT count(*) FROM workflow_messages"), i64(0))

	combined_preview_matches_apply(t)
}

// The clock is 2026-03-01: TWO_DAYS is 2 days old and SIXTY_DAYS 60.
@(private = "file")
TWO_DAYS :: "2026-02-27T00:00:00Z"
@(private = "file")
SIXTY_DAYS :: "2025-12-31T00:00:00Z"

@(private = "file")
add_message_at :: proc(f: Fixture, session, created: string) {
	execute(f, `INSERT INTO workflow_messages VALUES (?1,'{"m":1}','[]',?2)`, {session, created})
}

@(private = "file")
both_policies :: proc(f: Fixture, mode: gs.Mode) -> Store_Request {
	r := request(f)
	r.mode = mode
	r.results = {has_age = true, age_days = 1}
	r.messages = {has_age = true, age_days = 30}
	r.independent = true
	return r
}

// One preview and one apply over unchanged data select the same messages, though
// the results pass of the apply first splits the family and changes its date.
@(private = "file")
combined_preview_matches_apply :: proc(t: ^testing.T) {
	// Results two days old, the messages of one member 60 days old.
	{
		f := fixture()
		add_session(f, "old", "old", "", "completed", TWO_DAYS)
		add_session(f, "old-c", "old", "old", "completed", TWO_DAYS)
		add_message_at(f, "old", SIXTY_DAYS)
		add_message_at(f, "old-c", TWO_DAYS)
		add_session(f, "run", "run", "", "running", SIXTY_DAYS)
		add_message_at(f, "run", SIXTY_DAYS)
		execute(f, "INSERT INTO workflow_nested_invocations VALUES ('k','old','old-c','{}')")
		before := dump(f)
		preview := apply(both_policies(f, .Preview))
		testing.expect_value(t, preview.state, gs.Store_State.Done)
		testing.expect_value(t, dump(f), before)
		testing.expect_value(t, preview.results.totals.selected_count, 1)
		testing.expect_value(t, preview.messages.totals.selected_count, 1)
		// '{"m":1}' and '[]' are nine bytes.
		testing.expect_value(t, preview.messages.totals.selected_bytes, u64(9))

		done := apply(both_policies(f, .Apply))
		testing.expect_value(t, done.state, gs.Store_State.Done)
		testing.expect_value(t, done.results.removed_count, u64(1))
		testing.expect_value(t, done.messages.removed_count, u64(1))
		testing.expect_value(t, done.messages.removed_bytes, u64(9))
		testing.expect_value(t, count(f, "SELECT count(*) FROM session_message_retention_tombstones"), i64(1))
		testing.expect_value(t, count(f, "SELECT count(*) FROM session_message_retention_tombstones WHERE session_id='old'"), i64(1))
		testing.expect_value(t, count(f, "SELECT count(*) FROM workflow_messages WHERE workflow_execution_id='old-c'"), i64(1))
		testing.expect_value(t, count(f, "SELECT count(*) FROM workflow_messages WHERE workflow_execution_id='run'"), i64(1))
		testing.expect_value(t, stored(f, "run"), i64(1))
	}
	// The ages reversed: the retired session is dated by its new message.
	{
		g := fixture()
		add_session(g, "old", "old", "", "completed", SIXTY_DAYS)
		add_message_at(g, "old", TWO_DAYS)
		before := dump(g)
		preview := apply(both_policies(g, .Preview))
		testing.expect_value(t, preview.state, gs.Store_State.Done)
		testing.expect_value(t, dump(g), before)
		testing.expect_value(t, preview.results.totals.selected_count, 1)
		testing.expect_value(t, preview.messages.totals.selected_count, 0)
		testing.expect_value(t, preview.messages.totals.selected_bytes, u64(0))
		done := apply(both_policies(g, .Apply))
		testing.expect_value(t, done.state, gs.Store_State.Done)
		testing.expect_value(t, done.results.removed_count, u64(1))
		testing.expect_value(t, done.messages.removed_count, u64(0))
		testing.expect_value(t, count(g, "SELECT count(*) FROM workflow_messages"), i64(1))
		testing.expect_value(t, count(g, "SELECT count(*) FROM session_message_retention_tombstones"), i64(0))
	}
}

@(private = "file")
add_invocation :: proc(f: Fixture, key, parent, child: string) {
	execute(f, "INSERT INTO workflow_nested_invocations VALUES (?1,?2,?3,'{}')", {key, parent, child})
}

// An invocation inside a family counts once against the bound in the planning
// read and in the recheck, and every change between them refuses the family.
@(test)
internal_invocations_count_once_against_the_bound :: proc(t: ^testing.T) {
	when !FAULTS {
		testing.fail_now(t, "build the deletion tests with GCDELETE_FAULTS")
	} else {
		test_link_cap = 2
		defer test_link_cap = 0
		// Two parallel rows, then one beside a self-link: exactly at the bound.
		for second in ([2][2]string{{"old", "old-c"}, {"old-c", "old-c"}}) {
			f := fixture()
			add_old_family(f)
			add_invocation(f, "k1", "old", "old-c")
			add_invocation(f, "k2", second[0], second[1])
			out := apply(request(f))
			testing.expect_value(t, out.state, gs.Store_State.Done)
			testing.expect_value(t, out.results.removed_count, u64(1))
			testing.expect_value(t, out.results.changed, u64(0))
			testing.expect_value(t, stored(f, "old") + stored(f, "old-c"), i64(0))
			testing.expect_value(t, count(f, "SELECT count(*) FROM workflow_nested_invocations"), i64(0))
		}
		{
			f := fixture()
			add_old_family(f)
			for key in ([3]string{"k1", "k2", "k3"}) {add_invocation(f, key, "old", "old-c")}
			before := dump(f)
			out := apply(request(f))
			testing.expect_value(t, out.state, gs.Store_State.Unsupported)
			testing.expect_value(t, dump(f), before)
		}

		test_link_cap = 0
		changes := [?]proc(f: Fixture) {
			proc(f: Fixture) {
				add_invocation(f, "in", "outsider", "old-c")
				assert(count(f, "SELECT count(*) FROM workflow_nested_invocations WHERE invocation_key='in' AND parent_session_id='outsider' AND child_session_id='old-c'") == 1)
			},
			proc(f: Fixture) {
				add_invocation(f, "out", "old-c", "outsider")
				assert(count(f, "SELECT count(*) FROM workflow_nested_invocations WHERE invocation_key='out' AND parent_session_id='old-c' AND child_session_id='outsider'") == 1)
			},
			proc(f: Fixture) {
				add_session(f, "old-d", "old", "old", "completed", OLD_TIME)
				assert(count(f, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id='old-d' AND root_session_id='old' AND parent_session_id='old' AND header_json=?1",
					{header("old-d", "old", "old", "completed", OLD_TIME)}) == 1)
			},
		}
		fault_hook = inject
		defer fault_hook = nil
		for act, i in changes {
			f := fixture()
			add_old_family(f)
			add_invocation(f, "k1", "old", "old-c")
			seed_preserved_artifacts(f)
			armed = {point = .Before_Begin, fixture = f, act = act, capture = true}
			out := apply(request(f))
			testing.expectf(t, armed.ran == 1 && armed.act == nil, "change %d did not run", i)
			testing.expectf(t, out.results.changed == 1 && out.results.removed_count == 0, "change %d: %v", i, out.results)
			testing.expect_value(t, out.state, gs.Store_State.Done)
			testing.expect_value(t, reason_of(out.results.families, "old"), gs.Reason.Changed_During_Admission)
			testing.expectf(t, dump(f) == armed.store, "change %d: post-injection store changed", i)
			testing.expectf(t, artifact_snapshot(f) == armed.artifacts, "change %d: post-injection artifacts changed", i)
			testing.expectf(t, stored(f, "old") == 1 && stored(f, "old-c") == 1, "change %d: rows are gone", i)
		}
		fault_hook = nil
		recheck_visits_each_row_once(t)
	}
}

// Star and chain families of growing size beside the same unrelated rows: the
// recheck steps through each table once, not once per member.
@(private = "file")
recheck_visits_each_row_once :: proc(t: ^testing.T) {
	when FAULTS {
		UNRELATED :: 40
		for chain in ([2]bool{false, true}) {
			for size in ([2]int{4, 32}) {
				f := fixture()
				ids := make([]string, size, context.temp_allocator)
				for i in 0 ..< size {
					ids[i] = fmt.tprintf("m%03d", i)
					parent := "" if i == 0 else ids[i - 1 if chain else 0]
					add_session(f, ids[i], "m000", parent, "completed", OLD_TIME)
					if i > 0 {add_invocation(f, fmt.tprintf("k%d", i), parent, ids[i])}
				}
				for i in 0 ..< UNRELATED {
					id := fmt.tprintf("u%03d", i)
					add_session(f, id, id, "", "completed", FRESH_TIME)
					add_invocation(f, fmt.tprintf("x%d", i), id, id)
				}
				db: Db
				db.allocator = context.temp_allocator
				if !testing.expect(t, db_open(&db, f.database, OPEN_READWRITE)) {return}
				defer db_close(&db)
				schema, admitted := admit_schema(&db)
				testing.expect(t, admitted)
				sessions, state := read_family(&db, schema, ids, context.temp_allocator)
				testing.expect_value(t, state, Read_State.Ok)
				testing.expect_value(t, len(sessions), size)
				links, link_state := read_links(&db, schema, ids, context.temp_allocator)
				testing.expect_value(t, link_state, Read_State.Ok)
				testing.expect_value(t, len(links), size - 1)
				rows, invocations := size + UNRELATED, size - 1 + UNRELATED
				testing.expectf(t, recheck_family_steps > rows / 2 && recheck_family_steps <= rows, "%d members: %d snapshot steps of %d rows", size, recheck_family_steps, rows)
				testing.expectf(t, recheck_link_steps > invocations / 2 && recheck_link_steps <= invocations, "%d members: %d link steps of %d rows", size, recheck_link_steps, invocations)
			}
		}
	}
}

// Allocations of the temporary allocator, the one numbered `fail_at` refused.
@(private = "file")
Refusing :: struct {
	calls, fail_at: int,
	backing:        mem.Allocator,
}

@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, location := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Refusing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		state.calls += 1
		if state.calls == state.fail_at {return nil, .Out_Of_Memory}
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, location)
}

// A preview opens the store by this URI, so it is whole or nothing.
@(private = "file")
a_preview_uri_is_whole_or_refused :: proc(t: ^testing.T) {
	long := strings.repeat("a", 5000, context.temp_allocator)
	path := strings.concatenate({"/p/", long, "%b?c#d"}, context.temp_allocator)
	want := strings.concatenate({"file:/p/", long, "%25b%3Fc%23d?immutable=1"}, context.temp_allocator)
	refused, whole := 0, 0
	for fail_at in 1 ..= 16 {
		state := Refusing{fail_at = fail_at, backing = context.temp_allocator}
		// lifetime: the allocator is used only during the call below.
		uri, ok := immutable_uri(path, {refusing_proc, &state})
		if ok {
			whole += 1
			testing.expectf(t, uri == want, "allocation %d: a partial URI of %d bytes", fail_at, len(uri))
		} else {
			refused += 1
			testing.expectf(t, uri == "", "allocation %d: a refusal with text", fail_at)
		}
	}
	testing.expect(t, refused > 0 && whole > 0)

	f := fixture()
	add_old_family(f)
	before := dump(f)
	preview := request(f)
	preview.mode = .Preview
	testing.expect_value(t, apply(preview).state, gs.Store_State.Done)
	testing.expect_value(t, dump(f), before)
}
