#+test
#+build darwin
package reconcilestore

import "core:crypto/ed25519"
import "core:mem/virtual"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import tc "../../taskcommand"
import tr ".."

@(private = "file")
WORK_SCHEMA :: #load("../../../tests/task_command/schema.sql", string)
@(private = "file")
RUNTIME_SCHEMA :: #load("../../../tests/task_reconcile/schema.sql", string)

@(private = "file")
NOW :: tr.Instant{1_700_000_000, 0}
@(private = "file")
TTL_NANOS :: i64(60_000_000_000)

@(private = "file")
SEED := [?]cstring {
	"PRAGMA user_version=15",
	"INSERT INTO work_intents VALUES('i','{}')",
	`CREATE TABLE workflows (id TEXT PRIMARY KEY, definition_json TEXT NOT NULL, payloads_json TEXT NOT NULL,
		digest TEXT NOT NULL, source_kind TEXT NOT NULL, source_scope TEXT, active INTEGER NOT NULL, revision INTEGER NOT NULL)`,
	`INSERT INTO workflows VALUES('w','{"id":"w","nodes":[{"id":"one","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{}}}],"steps":[{"id":"one","nodeId":"one"}]}','{}','digest','user',NULL,1,1)`,
	`INSERT INTO work_tasks VALUES('done','i',1,0,'ready','{"id":"done","state":"ready","version":1,"fence":0,"plan":{"kind":"workflow","workflow":{"name":"w"}},"guard":{"lease":{"ttlMs":60000}}}')`,
	`INSERT INTO work_tasks VALUES('late','i',1,0,'ready','{"id":"late","state":"ready","version":1,"fence":0,"plan":{"kind":"workflow","workflow":{"name":"w"}},"guard":{"lease":{"ttlMs":60000}}}')`,
}

// A private seeded database. The caller context allocator must be an arena.
@(private = "file")
Fixture :: struct {
	database, directory: string,
}

@(private = "file")
fixture_open :: proc(t: ^testing.T) -> (out: Fixture) {
	base := posix.getenv("TMPDIR")
	testing.expect(t, base != nil)
	pattern := strings.concatenate({string(base), "/task-run.XXXXXX"})
	template := make([]u8, len(pattern) + 1)
	copy(template, pattern)
	made := posix.mkdtemp(raw_data(template))
	testing.expect(t, made != nil)
	resolved: [posix.PATH_MAX]u8
	real := posix.realpath(made, raw_data(resolved[:]))
	testing.expect(t, real != nil)
	out.directory = strings.clone(string(real))
	out.database = strings.concatenate({out.directory, "/db.sqlite"})
	fd := posix.open(strings.clone_to_cstring(out.database), {.CREAT, .EXCL, .WRONLY}, transmute(posix.mode_t)u16(0o600))
	testing.expect(t, fd >= 0)
	posix.close(fd)

	db := Db{allocator = context.allocator}
	defer db_close(&db)
	testing.expect(t, db_open(&db, out.database, OPEN_READWRITE))
	for schema in ([]string{WORK_SCHEMA, RUNTIME_SCHEMA}) {
		rest := schema
		for line in strings.split_lines_iterator(&rest) {
			// The work tables of the reconciliation fixture are narrower, so only its runtime tables apply.
			if line == "" || (schema == RUNTIME_SCHEMA && !strings.has_prefix(line, "CREATE TABLE workflow_")) {continue}
			testing.expect(t, run(&db, strings.clone_to_cstring(line)), db.failed)
		}
	}
	for statement in SEED {
		testing.expect(t, run(&db, statement), db.failed)
	}
	return
}

@(private = "file")
fixture_close :: proc(f: Fixture) {
	_ = posix.unlink(strings.clone_to_cstring(f.database))
	_ = posix.unlink(strings.clone_to_cstring(strings.concatenate({f.directory, "/owner.lock"})))
	_ = posix.rmdir(strings.clone_to_cstring(f.directory))
}

@(private = "file")
integer :: proc(t: ^testing.T, database: string, sql: cstring) -> i64 {
	db := Db{allocator = context.allocator}
	defer db_close(&db)
	testing.expect(t, db_open(&db, database, OPEN_READONLY))
	n, ok := one_integer(&db, sql)
	testing.expect(t, ok, db.failed)
	return n
}

@(private = "file")
execute_one :: proc(t: ^testing.T, database: string, sql: cstring) {
	db := Db{allocator = context.allocator}
	defer db_close(&db)
	testing.expect(t, db_open(&db, database, OPEN_READWRITE))
	testing.expect(t, run(&db, sql), db.failed)
}

@(private = "file")
request :: proc(t: ^testing.T, database, task, suffix: string, ttl_nanos: i64) -> Run_Request {
	rows, failure := read_tasks(database, task)
	testing.expect_value(t, failure, "")
	testing.expect_value(t, len(rows), 1)
	if len(rows) != 1 {return {}}
	prepared, parsed := tc.json_parse(rows[0])
	testing.expect(t, parsed)
	pin, found, pin_failure := run_workflow_pin(database, "w", .Any)
	testing.expect_value(t, pin_failure, "")
	testing.expect(t, found)
	pins := make(map[string]Run_Workflow_Pin)
	pins["w"] = pin
	signing: ed25519.Private_Key
	defer ed25519.private_key_clear(&signing)
	if !testing.expect(t, ed25519.private_key_generate(&signing)) {return {}}
	key: [ed25519.PUBLIC_KEY_SIZE]u8
	ed25519.private_key_public_bytes(&signing, key[:])

	return {
		task = task,
		workflow = "w",
		session = strings.concatenate({"session-", suffix}),
		attempt = strings.concatenate({"attempt-", suffix}),
		decision = strings.concatenate({"decision-", suffix}),
		claim = suffix,
		credential = "0123456789abcdefghijklmnopqrstuv",
		launch_token = "0123456789abcdefghijklmnopqrstuw",
		expected_version = 1,
		ttl_nanos = ttl_nanos,
		heartbeat_nanos = tc.DEFAULT_HEARTBEAT_MS * tc.NANOS_PER_MILLI,
		prepared_task = prepared,
		workflows = pins,
		ticket = 1,
		mode = .Foreground,
		report_key = key,
	}
}

@(private = "file")
deliver_fixture :: proc(t: ^testing.T, database: string, owner: Run_Owner, now: tr.Instant) {
	testing.expect_value(t, run_deliver(database, owner, "0123456789abcdefghijklmnopqrstuv", "0123456789abcdefghijklmnopqrstuw", now), "")
}

// Every write of a stale owner must be refused.
@(private = "file")
refuses_owner :: proc(t: ^testing.T, database: string, owner: Run_Owner) {
	testing.expect_value(t, run_renew(database, owner, TTL_NANOS, NOW), "task lease lost")
	testing.expect_value(t, run_record(database, owner, {session = owner.session, status = .Completed}, NOW), "task lease lost")
	_, unsettled, _ := run_settle(database, owner, NOW)
	testing.expect_value(t, unsettled, "task lease lost")
	final_record := Run_Record{session = owner.session, status = .Completed}
	receipt, with_record, stop := run_settle(database, owner, NOW, final_record = &final_record)
	testing.expect_value(t, with_record, "task lease lost")
	testing.expect_value(t, stop, tc.Run_Refusal.Lease_Lost)
	testing.expect_value(t, receipt, Run_Receipt{})
}

// Reopen on each observation and compare the complete checkpoint and close rows.
@(private = "file")
settlement_rows :: proc(t: ^testing.T, database: string) -> [10]string {
	db := Db{allocator = context.allocator}
	defer db_close(&db)
	testing.expect(t, db_open(&db, database, OPEN_READONLY))
	queries := [?]cstring{
		"SELECT json_group_array(json_array(id,state,version,fence,payload_json)) FROM work_tasks ORDER BY id",
		"SELECT json_group_array(json_array(session_id,state,launch_phase,generation,superseded_by_fence,payload_json)) FROM work_attempts",
		"SELECT json_group_array(json_array(session_id,state,fence,credential_digest,expires_at)) FROM work_leases",
		"SELECT json_group_array(json_array(session_id,generation,owner,phase,execution_id)) FROM workflow_session_claims",
		"SELECT json_group_array(json_array(id,payload_json)) FROM work_evidence ORDER BY id",
		"SELECT json_group_array(json_array(session_id,root_session_id,parent_session_id,header_json)) FROM workflow_runtime_snapshots",
		"SELECT json_group_array(json_array(session_id,ordinal,root_session_id,payload_sha256)) FROM workflow_runtime_executions",
		"SELECT json_group_array(json_array(root_session_id,sha256,hex(payload))) FROM workflow_runtime_payloads",
		"SELECT json_group_array(json_array(id,payload_json)) FROM work_decisions ORDER BY id",
		"SELECT json_group_array(json_array(id,payload_json)) FROM work_handovers ORDER BY id",
	}
	rows: [len(queries)]string
	for query, i in queries {
		value, ok := one_text(&db, query)
		testing.expect(t, ok, db.failed)
		rows[i] = value
	}
	return rows
}

@(test)
run_store_refuses_duplicate_start_and_stale_settlement :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil)
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)

	f := fixture_open(t)
	defer fixture_close(f)
	database := f.database

	owner, refused := run_admit(database, request(t, database, "done", "first", TTL_NANOS), NOW)
	testing.expect_value(t, refused, "")
	deliver_fixture(t, database, owner, NOW)
	_, again := run_admit(database, request(t, database, "done", "second", TTL_NANOS), NOW)
	testing.expect_value(t, again, "task is not runnable")
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_attempts"), 1)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM workflow_runtime_snapshots"), 1)

	_, early, _ := run_settle(database, owner, NOW)
	testing.expect_value(t, early, "session has not finished")

	wrong_fence := owner
	wrong_fence.fence += 1
	refuses_owner(t, database, wrong_fence)
	wrong_secret := owner
	wrong_secret.digest = "0"
	refuses_owner(t, database, wrong_secret)
	digests_only := owner
	digests_only.credential, digests_only.launch_token = "", ""
	refuses_owner(t, database, digests_only)
	testing.expect_value(t, run_abort(database, digests_only, .Executor_Stopped, NOW), "task lease lost")
	testing.expect_value(t, run_abort(database, wrong_secret, .Executor_Stopped, NOW), "task lease lost")
	testing.expect_value(t, integer(t, database, "SELECT version FROM work_tasks WHERE id='done'"), 2)

	testing.expect_value(t, run_record(database, owner,
		{session = owner.session, status = .Running, payload = `{"executionId":"prefix","backend":"local"}`}, NOW), "")
	final_record := Run_Record{session = owner.session, status = .Completed}
	prefix := settlement_rows(t, database)
	testing.expect_value(t, run_record(database, owner, final_record, NOW), "root result requires settlement")
	testing.expect_value(t, run_record(database, owner,
		{session = owner.session, status = .Failed, failure = tc.LOOP_NOT_CONVERGING}, NOW), "root result requires settlement")
	// A live executor cannot publish its own final record. Verify that
	// refusal separately before exercising the stopped writer's checks.
	premature, rejected_live, _ := run_settle(database, owner, NOW, final_record = &final_record)
	testing.expect_value(t, rejected_live, REGISTRATION_UNVERIFIED)
	testing.expect_value(t, premature, Run_Receipt{})
	testing.expect_value(t, settlement_rows(t, database), prefix)
	// A delivered worker sees a malformed terminal prefix. After stopping,
	// the same worker has lost its lease and can no longer record progress.
	execute_one(t, database, "CREATE TABLE checkpoint AS SELECT header_json FROM workflow_runtime_snapshots")
	execute_one(t, database, "UPDATE workflow_runtime_snapshots SET header_json=json_set((SELECT header_json FROM checkpoint),'$.status','completed')")
	live_legacy := settlement_rows(t, database)
	testing.expect_value(t, run_record(database, owner, {session = owner.session, status = .Running}, NOW), "session has not finished")
	testing.expect_value(t, settlement_rows(t, database), live_legacy)
	execute_one(t, database, "UPDATE workflow_runtime_snapshots SET header_json=(SELECT header_json FROM checkpoint)")
	testing.expect_value(t, settlement_rows(t, database), prefix)
	testing.expect_value(t, run_mark_stopped(database, owner, NOW), "")
	prefix = settlement_rows(t, database)
	wrong_root := final_record
	wrong_root.session = "session-other"
	empty, rejected, _ := run_settle(database, owner, NOW, final_record = &wrong_root)
	testing.expect_value(t, rejected, "session has not finished")
	testing.expect_value(t, empty, Run_Receipt{})
	testing.expect_value(t, settlement_rows(t, database), prefix)

	execute_one(t, database, "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$._rielaExecutionWitness','bad')")
	damaged := settlement_rows(t, database)
	empty, rejected, _ = run_settle(database, owner, NOW, final_record = &final_record)
	testing.expect_value(t, rejected, SESSION_UNVERIFIED)
	testing.expect_value(t, empty, Run_Receipt{})
	testing.expect_value(t, settlement_rows(t, database), damaged)
	execute_one(t, database, "UPDATE workflow_runtime_snapshots SET header_json=json_set((SELECT header_json FROM checkpoint),'$.status','completed')")
	legacy := settlement_rows(t, database)
	empty, rejected, _ = run_settle(database, owner, NOW)
	testing.expect_value(t, rejected, "session has not finished")
	testing.expect_value(t, empty, Run_Receipt{})
	empty, rejected, _ = run_settle(database, owner, NOW, final_record = &final_record)
	testing.expect_value(t, rejected, "session has not finished")
	testing.expect_value(t, empty, Run_Receipt{})
	testing.expect_value(t, run_record(database, owner, {session = owner.session, status = .Running}, NOW), tc.run_refusal_message(.Lease_Lost))
	testing.expect_value(t, settlement_rows(t, database), legacy)
	execute_one(t, database, "UPDATE workflow_runtime_snapshots SET header_json=(SELECT header_json FROM checkpoint)")
	testing.expect_value(t, settlement_rows(t, database), prefix)

	execute_one(t, database, "CREATE TRIGGER reject_outcome BEFORE INSERT ON work_evidence WHEN json_extract(NEW.payload_json,'$.kind')='sessionOutcome' BEGIN SELECT RAISE(ABORT,'outcome refused'); END")
	empty, rejected, _ = run_settle(database, owner, NOW, final_record = &final_record)
	testing.expect_value(t, rejected, "work store error: outcome refused")
	testing.expect_value(t, empty, Run_Receipt{})
	testing.expect_value(t, settlement_rows(t, database), prefix)
	execute_one(t, database, "DROP TRIGGER reject_outcome")

	execute_one(t, database, "CREATE TABLE parent (id INTEGER PRIMARY KEY)")
	execute_one(t, database, "CREATE TABLE deferred_check (id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED)")
	execute_one(t, database, "CREATE TRIGGER reject_commit AFTER INSERT ON work_evidence WHEN json_extract(NEW.payload_json,'$.kind')='sessionOutcome' BEGIN INSERT INTO deferred_check VALUES(1); END")
	empty, rejected, _ = run_settle(database, owner, NOW, final_record = &final_record)
	testing.expect_value(t, rejected, "work store error: FOREIGN KEY constraint failed")
	testing.expect_value(t, empty, Run_Receipt{})
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM deferred_check"), 0)
	testing.expect_value(t, settlement_rows(t, database), prefix)
	execute_one(t, database, "DROP TRIGGER reject_commit")

	receipt, unsettled, _ := run_settle(database, owner, NOW, final_record = &final_record)
	testing.expect_value(t, unsettled, "")
	testing.expect_value(t, receipt.task_state, "succeeded")
	_, twice, _ := run_settle(database, owner, NOW)
	testing.expect_value(t, twice, "task lease lost")
	refuses_owner(t, database, owner)
	testing.expect_value(t, integer(t, database, "SELECT version FROM work_tasks WHERE id='done'"), 3)

	// An expired lease cannot write or settle. Its owner can still give it up.
	stale, late := run_admit(database, request(t, database, "late", "third", TTL_NANOS), tr.Instant{NOW.seconds - 120, 0})
	testing.expect_value(t, late, "")
	deliver_fixture(t, database, stale, tr.Instant{NOW.seconds - 120, 0})
	refuses_owner(t, database, stale)
	testing.expect_value(t, run_abort(database, stale, .Executor_Stopped, NOW), "")
	refuses_owner(t, database, stale)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_attempts WHERE state='reconciled' AND launch_phase='fenced'"), 1)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_tasks WHERE id='late' AND state='needsDecision' AND version=3 AND fence=2"), 1)
}

@(test)
run_store_closes_cancellation_and_recovers_fenced_owners :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil)
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)

	f := fixture_open(t)
	defer fixture_close(f)
	database := f.database

	owner, refused := run_admit(database, request(t, database, "done", "first", TTL_NANOS), NOW)
	testing.expect_value(t, refused, "")
	deliver_fixture(t, database, owner, NOW)
	testing.expect_value(t, run_child(database, owner, "session-child", owner.session, "w", NOW), "")
	testing.expect_value(t, run_cancel(database, owner, NOW), "session has not finished")
	execute_one(t, database, "INSERT INTO work_cancellations VALUES('session-first',1,0,'cancel')")
	testing.expect_value(t, run_renew(database, owner, TTL_NANOS, NOW), "cancellation is pending")
	testing.expect_value(t, run_abort(database, owner, .Executor_Stopped, NOW), "cancellation is pending")
	final_record := Run_Record{session = owner.session, status = .Failed, failure = tc.LOOP_NOT_CONVERGING}
	before := settlement_rows(t, database)
	receipt, unsettled, stop := run_settle(database, owner, NOW, final_record = &final_record)
	testing.expect_value(t, unsettled, "cancellation is pending")
	testing.expect_value(t, stop, tc.Run_Refusal.Cancellation_Pending)
	testing.expect_value(t, receipt, Run_Receipt{})
	testing.expect_value(t, settlement_rows(t, database), before)
	testing.expect_value(t, run_cancel(database, owner, NOW), "")
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_tasks WHERE id='done' AND state='cancelled' AND version=3 AND fence=2"), 1)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_attempts WHERE state='reconciled' AND launch_phase='settled'"), 1)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_leases WHERE state='released' AND credential_digest IS NULL"), 1)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_cancellations WHERE pending=0 AND pending_handover=0"), 1)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM workflow_session_claims WHERE phase<>'released'"), 0)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM workflow_runtime_snapshots WHERE json_extract(header_json,'$.status')='cancelled'"), 2)
	testing.expect_value(t, run_cancel(database, owner, NOW), "task lease lost")

	// An external reconcile leaves a fenced attempt that only a decision frees.
	stale, late := run_admit(database, request(t, database, "late", "second", TTL_NANOS), tr.Instant{NOW.seconds - 120, 0})
	testing.expect_value(t, late, "")
	queued := settlement_rows(t, database)
	testing.expect_value(t, apply(database, {stale.session}, NOW), REGISTRATION_UNVERIFIED)
	testing.expect_value(t, settlement_rows(t, database), queued)
	then := tr.Instant{NOW.seconds - 120, 0}
	deliver_fixture(t, database, stale, then)
	testing.expect_value(t, run_record(database, stale, {session = stale.session, status = .Running}, then), "")
	testing.expect_value(t, run_mark_stopped(database, stale, then), "")
	testing.expect_value(t, apply(database, {stale.session}, NOW), "")
	_, early := run_admit(database, request(t, database, "late", "third", TTL_NANOS), NOW)
	testing.expect_value(t, early, "task is not runnable")
	rerun := Decide_Input{task = "late", principal = "local", decision_id = "d-1", expected = 3, choice = .Rerun}
	testing.expect_value(t, decide_task(database, rerun, NOW), "task does not need a decision")
	refuses_owner(t, database, stale)
	for fence in ([2]i64{3, 2}) {
		if fence == 3 {
			execute_one(t, database, "UPDATE work_tasks SET fence=3,payload_json=json_set(payload_json,'$.fence',3) WHERE id='late'")
			testing.expect_value(t, decide_recovering(database, rerun, NOW), "task does not need a decision")
		} else {
			execute_one(t, database, "UPDATE work_tasks SET fence=2,payload_json=json_set(payload_json,'$.fence',2) WHERE id='late'")
			old_version := rerun
			old_version.expected = 2
			testing.expect_value(t, decide_recovering(database, old_version, NOW), "task version conflict")
		}
		testing.expect_value(t, integer(t, database, "SELECT fence FROM work_tasks WHERE id='late' AND state='running' AND version=3 AND json_extract(payload_json,'$.fence')=fence"), fence)
		testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_attempts WHERE task_id='late' AND state='terminal' AND launch_phase='fenced'"), 1)
		testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_decisions WHERE task_id='late'"), 1)
		testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_decision_applications WHERE decision_id='d-1'"), 0)
	}
	testing.expect_value(t, decide_recovering(database, rerun, NOW), "")
	testing.expect(t, decide_recovering(database, rerun, NOW) != "")
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_decisions WHERE task_id='late' AND json_extract(payload_json,'$.producer')='human' AND json_extract(payload_json,'$.kind.kind')='rerun'"), 1)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_decision_applications WHERE decision_id='d-1' AND json_extract(payload_json,'$.fromVersion')=3 AND json_extract(payload_json,'$.toVersion')=4"), 1)
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_attempts WHERE session_id='session-second' AND state='reconciled'"), 1)
	next := request(t, database, "late", "fourth", TTL_NANOS)
	next.expected_version = 4
	_, reran := run_admit(database, next, NOW)
	testing.expect_value(t, reran, "")
	testing.expect_value(t, integer(t, database, "SELECT generation FROM work_attempts WHERE session_id='session-fourth'"), 2)
	// Only the first start of a task is a runner decision.
	testing.expect_value(t, integer(t, database, "SELECT count(*) FROM work_decisions WHERE task_id='late' AND json_extract(payload_json,'$.producer')='runner'"), 1)
}

@(test)
run_store_refuses_unpinned_inputs_before_writing :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)

	f := fixture_open(t)
	defer fixture_close(f)
	database := f.database
	prepared := request(t, database, "done", "pinned", TTL_NANOS)
	baseline := settlement_rows(t, database)

	missing := prepared
	missing.launch_token = ""
	_, missing_launch := run_admit(database, missing, NOW)
	testing.expect_value(t, missing_launch, "invalid task launch credentials")
	missing = prepared
	missing.credential = ""
	_, missing_lease := run_admit(database, missing, NOW)
	testing.expect_value(t, missing_lease, "invalid task launch credentials")
	invalid_ttl := prepared
	invalid_ttl.ttl_nanos = -1
	_, bad_policy := run_admit(database, invalid_ttl, NOW)
	testing.expect_value(t, bad_policy, "invalid task lease policy")
	execute_one(t, database, "UPDATE workflows SET revision=2 WHERE id='w'")
	_, stale_pin := run_admit(database, prepared, NOW)
	testing.expect_value(t, stale_pin, "task is not runnable")
	testing.expect_value(t, settlement_rows(t, database), baseline)

	execute_one(t, database, "UPDATE workflows SET revision=1 WHERE id='w'")
	_, admitted := run_admit(database, prepared, NOW)
	testing.expect_value(t, admitted, "")
}

@(test)
run_store_rechecks_tree_scope_placement_and_budget :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)
	f := fixture_open(t)
	defer fixture_close(f)
	database := f.database

	execute_one(t, database, `UPDATE workflows SET definition_json=json_set(definition_json,'$.steps[0].transitions',
		json('[{"toStepId":"one","toWorkflowId":"c"}]')) WHERE id='w'`)
	execute_one(t, database, "INSERT INTO workflows SELECT 'c',json_set(definition_json,'$.id','c','$.steps[0].transitions',json('[]')),payloads_json,digest,source_kind,source_scope,active,revision FROM workflows WHERE id='w'")
	prepared := request(t, database, "done", "tree", TTL_NANOS)
	callee, found, problem := run_workflow_pin(database, "c", .Any)
	if !testing.expect(t, found && problem == "", problem) {return}
	prepared.workflows["c"] = callee

	rows := settlement_rows(t, database)
	execute_one(t, database, `UPDATE workflows SET payloads_json='{"added":true}' WHERE id='c'`)
	_, changed := run_admit(database, prepared, NOW)
	testing.expect_value(t, changed, "task is not runnable")
	testing.expect_value(t, settlement_rows(t, database), rows)
	execute_one(t, database, `UPDATE workflows SET payloads_json='{}' WHERE id='c'`)

	execute_one(t, database, `UPDATE work_tasks SET payload_json=json_set(payload_json,'$.plan.workflow.scope','project') WHERE id='done'`)
	rows = settlement_rows(t, database)
	_, scope := run_admit(database, prepared, NOW)
	testing.expect_value(t, scope, "task is not runnable")
	testing.expect_value(t, settlement_rows(t, database), rows)
	execute_one(t, database, `UPDATE work_tasks SET payload_json=json_remove(payload_json,'$.plan.workflow.scope') WHERE id='done'`)

	execute_one(t, database, `UPDATE work_tasks SET payload_json=json_set(payload_json,'$.placement',json('{"kind":"remote"}')) WHERE id='done'`)
	rows = settlement_rows(t, database)
	_, placement := run_admit(database, prepared, NOW)
	testing.expect_value(t, placement, "unsupported task placement")
	testing.expect_value(t, settlement_rows(t, database), rows)
	execute_one(t, database, `UPDATE work_tasks SET payload_json=json_remove(payload_json,'$.placement') WHERE id='done'`)

	execute_one(t, database, `UPDATE work_tasks SET payload_json=json_set(payload_json,'$.guard.budget',json('{}')) WHERE id='done'`)
	rows = settlement_rows(t, database)
	_, budget := run_admit(database, prepared, NOW)
	testing.expect_value(t, budget, "unsupported task guard")
	testing.expect_value(t, settlement_rows(t, database), rows)
	execute_one(t, database, `UPDATE work_tasks SET payload_json=json_remove(payload_json,'$.guard.budget') WHERE id='done'`)
	_, admitted := run_admit(database, prepared, NOW)
	testing.expect_value(t, admitted, "")
}

@(private = "file")
policy_fixture_task :: proc(t: ^testing.T, db: string, guard_patch, completion: string) {
	writer := Db{allocator = context.allocator}
	defer db_close(&writer)
	testing.expect(t, db_open(&writer, db, OPEN_READWRITE))
	testing.expect(t, run(&writer, `UPDATE work_tasks SET payload_json=json_patch(payload_json,
		json_object('intentId','i','dependsOn',json('[]'),'title','fixture','instruction','fixture',
		'guard',json_patch(json('{"onViolation":"fail","lease":{"ttlMs":60000,"heartbeatMs":15000}}'),json(?1)),
		'completion',json(?2),'director',json('{"deterministic":{
			"rerunOnAdapterFailure":false,"rerunOnNodeTimeout":false,"rerunOnInactivity":false,"recoverOnGateRejection":false,"handoverOnInactivity":false},
			"humanEscalation":{"escalateOnGuardViolation":true}}'),
		'trigger',json('{"kind":"manual"}'))) WHERE id='done'`, {guard_patch, completion}, 1), writer.failed)
}

@(private = "file")
PLAIN_COMPLETION :: `{"gates":[],"verification":[],"acceptance":[],"requiresHumanAccept":false}`
@(private = "file")
HUMAN_COMPLETION :: `{"gates":[],"verification":[],"acceptance":[],"requiresHumanAccept":true}`

@(private = "file")
policy_record_prefix :: proc(t: ^testing.T, db: string, owner: Run_Owner, at: tr.Instant, execution := "first") {
	payload, allocation := strings.concatenate({`{"executionId":"`, execution,
		`","backend":"local","stepId":"one","status":"completed","acceptedOutput":{"value":1}}`})
	if !testing.expect(t, allocation == nil) {return}
	testing.expect_value(t, run_record(db, owner, {session = owner.session, status = .Running, payload = payload}, at), "")
}

@(private = "file")
policy_complete :: proc(t: ^testing.T, db: string, owner: Run_Owner, at: tr.Instant) -> Run_Receipt {
	testing.expect_value(t, run_mark_stopped(db, owner, at), "")
	record := Run_Record{session = owner.session, status = .Completed}
	receipt, failure, refusal := run_settle(db, owner, at, final_record = &record)
	testing.expect_value(t, failure, "")
	testing.expect_value(t, refusal, tc.Run_Refusal.None)
	return receipt
}

@(test)
run_policy_spent_attempt_and_measured_zero_tokens :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)
	f := fixture_open(t)
	defer fixture_close(f)
	db := f.database
	policy_fixture_task(t, db, `{"budget":{"maxAttempts":1,"maxTotalTokens":1,"maxProposals":1}}`, HUMAN_COMPLETION)

	start := request(t, db, "done", "first", TTL_NANOS)
	owner, failure := run_admit(db, start, NOW)
	if !testing.expect(t, failure == "", failure) {return}
	testing.expect(t, owner.policy.active)
	competing := request(t, db, "done", "competing", TTL_NANOS)
	competing.expected_version = 2
	_, competing_failure := run_admit(db, competing, NOW)
	testing.expect(t, competing_failure != "")
	deliver_fixture(t, db, owner, NOW)
	policy_record_prefix(t, db, owner, NOW)
	receipt := policy_complete(t, db, owner, NOW)
	testing.expect_value(t, receipt.status, tc.Session_Status.Completed)
	testing.expect_value(t, receipt.task_state, "needsDecision")
	testing.expect_value(t, integer(t, db, `SELECT count(*) FROM work_attempts WHERE
		json_extract(payload_json,'$.outcome.costs[0].totalTokens') IS 0`), 1)
	testing.expect_value(t, integer(t, db, `SELECT count(*) FROM work_evidence
		WHERE json_extract(payload_json,'$.kind') IS 'guardEvidenceUnavailable'`), 0)
	testing.expect_value(t, decide_task(db, {task = "done", principal = "operator", decision_id = "rerun-policy",
		expected = 3, choice = .Rerun}, NOW), "")
	before := settlement_rows(t, db)
	rerun := request(t, db, "done", "second", TTL_NANOS)
	rerun.expected_version = 4
	refused, exhausted := run_admit(db, rerun, NOW)
	testing.expect_value(t, refused.ticket, 0)
	testing.expect_value(t, exhausted, "task guard exhausted")
	testing.expect_value(t, settlement_rows(t, db), before)
	testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_attempts"), 1)
}

@(test)
run_policy_report_gate_order_and_store_reopen :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)

	for fixture in ([]struct{third, task_state: string, ambiguous, human: bool}{
		{"accepted", "succeeded", false, false},
		{"accepted", "needsDecision", false, true},
		{"rejected", "needsDecision", false, false},
		{"accepted", "needsDecision", true, false},
	}) {
		f := fixture_open(t)
		defer fixture_close(f)
		db := f.database
		policy_fixture_task(t, db, "{}", `{"gates":[
			{"id":"a","stepId":"one","required":true},{"id":"b","stepId":"one","required":true}],
			"verification":[],"acceptance":[],"requiresHumanAccept":false}`)
		if fixture.human {
			execute_one(t, db, "UPDATE work_tasks SET payload_json=json_set(payload_json,'$.completion.requiresHumanAccept',json('true')) WHERE id='done'")
		}
		owner, failure := run_admit(db, request(t, db, "done", "projection", TTL_NANOS), NOW)
		if !testing.expect(t, failure == "", failure) {return}
		deliver_fixture(t, db, owner, NOW)
		policy_record_prefix(t, db, owner, NOW)
		if fixture.ambiguous {policy_record_prefix(t, db, owner, NOW)}
		{
			writer := Db{allocator = context.allocator}
			defer db_close(&writer)
			testing.expect(t, db_open(&writer, db, OPEN_READWRITE))
			for evidence in ([][3]string{{"z-first", "a", "rejected"}, {"y-second", "b", "accepted"}, {"a-last", "a", fixture.third}}) {
				testing.expect(t, run(&writer, `INSERT INTO work_evidence VALUES(?1,?2,?3,
					json_object('kind','gate','payload',json_object('gateId',?4,'stepId','one',
					'stepExecutionId','first','decision',?5,'blockingFindingCount',0)))`,
					{evidence[0], owner.task, owner.session, evidence[1], evidence[2]}, 1), writer.failed)
			}
		}
		receipt := policy_complete(t, db, owner, NOW)
		testing.expect_value(t, receipt.task_state, fixture.task_state)
		testing.expect_value(t, receipt.status, tc.Session_Status.Completed)
		testing.expect_value(t, integer(t, db, `SELECT count(*) FROM work_evidence WHERE json_extract(payload_json,'$.kind')='gate'`), 3)
		testing.expect_value(t, integer(t, db, `SELECT json_array_length(payload_json,'$.outcome.gateResults') FROM work_attempts`),
			0 if fixture.ambiguous else 3)
		if !fixture.ambiguous {
			testing.expect_value(t, integer(t, db, `SELECT
				json_extract(payload_json,'$.outcome.gateResults[0].decision')='rejected'
				AND json_extract(payload_json,'$.outcome.gateResults[1].gateId')='b'
				AND json_extract(payload_json,'$.outcome.gateResults[2].gateId')='a' FROM work_attempts`), 1)
		}
		if fixture.task_state == "needsDecision" {
			before := settlement_rows(t, db)
			testing.expect_value(t, decide_task(db, {task = "done", principal = "operator", decision_id = "gate-consent",
				expected = 3, choice = .Accept}, NOW), "" if fixture.human else "completion is not satisfied")
			if fixture.human {
				testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_tasks WHERE id='done' AND state='succeeded' AND version=4 AND fence=2"), 1)
			} else {
				testing.expect_value(t, settlement_rows(t, db), before)
			}
		}
	}
}

@(test)
run_policy_live_wall_stop_is_atomic_with_prefix_and_stop_decision :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)
	f := fixture_open(t)
	defer fixture_close(f)
	db := f.database
	policy_fixture_task(t, db, `{"onViolation":"askDirector","budget":{"maxWallClockMs":50}}`, PLAIN_COMPLETION)
	owner, failure := run_admit(db, request(t, db, "done", "interrupt", TTL_NANOS), NOW)
	if !testing.expect(t, failure == "", failure) {return}
	deliver_fixture(t, db, owner, NOW)
	policy_record_prefix(t, db, owner, NOW)
	early, early_error, _ := run_guard_checkpoint(db, owner, {ordinal = 1, wall_ms = {known = true, value = 49}},
		later(NOW, 49 * tc.NANOS_PER_MILLI))
	testing.expect_value(t, early_error, "")
	testing.expect(t, !early.interrupt)
	at := later(NOW, 50 * tc.NANOS_PER_MILLI)
	late := Run_Record{session = owner.session, status = .Running,
		payload = `{"executionId":"late","stepId":"one","backend":"local","status":"completed"}`}
	observation, checkpoint_error, _ := run_guard_checkpoint(db, owner,
		{ordinal = 1, wall_ms = {known = true, value = 50}}, at, record = &late)
	if !testing.expect(t, checkpoint_error == "" && observation.interrupt, checkpoint_error) {return}
	testing.expect_value(t, run_mark_stopped(db, owner, at), "")
	prefix := settlement_rows(t, db)
	stale := observation
	stale.progress.ordinal = 0
	receipt, stale_error, _ := run_settle(db, owner, at, guard = &stale)
	testing.expect(t, stale_error != "" && receipt == {})
	testing.expect_value(t, settlement_rows(t, db), prefix)
	execute_one(t, db, "CREATE TRIGGER refuse_guard BEFORE UPDATE ON work_tasks WHEN NEW.state='failed' BEGIN SELECT RAISE(ABORT,'guard rollback'); END")
	aborted: string
	receipt, aborted, _ = run_settle(db, owner, at, guard = &observation)
	testing.expect(t, aborted != "" && receipt == {})
	testing.expect_value(t, settlement_rows(t, db), prefix)
	testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_decisions WHERE json_extract(payload_json,'$.kind.kind')='stop'"), 0)
	execute_one(t, db, "DROP TRIGGER refuse_guard")
	receipt, failure, _ = run_settle(db, owner, at, guard = &observation)
	if !testing.expect(t, failure == "", failure) {return}
	testing.expect_value(t, receipt.status, tc.Session_Status.Failed)
	testing.expect_value(t, receipt.failure, "budgetExceeded")
	testing.expect_value(t, receipt.task_state, "failed")
	testing.expect_value(t, tc.run_exit_code(receipt.status, receipt.failure, false, false, false), 1)
	testing.expect_value(t, integer(t, db, "SELECT count(*) FROM workflow_runtime_executions"), 1)
	testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_leases WHERE state='released' AND credential_digest IS NULL"), 1)
	testing.expect_value(t, integer(t, db, "SELECT count(*) FROM workflow_session_claims WHERE phase='released'"), 1)
	testing.expect_value(t, integer(t, db, `SELECT count(*) FROM work_decisions d JOIN work_evidence e
		ON e.id=json_extract(d.payload_json,'$.caused_by[0]')
		WHERE d.id='decision-report-attempt-interrupt' AND json_extract(d.payload_json,'$.producer')='system'
		AND json_extract(d.payload_json,'$.kind.kind')='stop' AND json_array_length(d.payload_json,'$.caused_by')=1
		AND json_extract(e.payload_json,'$.code')='wallClockBudget'`), 1)
	testing.expect_value(t, integer(t, db, `SELECT count(*) FROM work_evidence
		WHERE json_extract(payload_json,'$.kind') IN ('ownerLoss','leaseLost')`), 0)
	testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_pending_reservations"), 0)
	before := settlement_rows(t, db)
	repeated: string
	receipt, repeated, _ = run_settle(db, owner, at, guard = &observation)
	testing.expect(t, repeated != "" && receipt == {})
	testing.expect_value(t, settlement_rows(t, db), before)
}

@(test)
run_policy_warn_retained_after_progress_and_renewal :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)
	f := fixture_open(t)
	defer fixture_close(f)
	db := f.database
	policy_fixture_task(t, db, `{"onViolation":"warn","inactivity":{"stallTimeoutMs":50,"monitorIntervalMs":10,
		"heartbeatBackends":["local"]}}`, PLAIN_COMPLETION)
	owner, failure := run_admit(db, request(t, db, "done", "warn", TTL_NANOS), NOW)
	if !testing.expect(t, failure == "", failure) {return}
	deliver_fixture(t, db, owner, NOW)
	policy_record_prefix(t, db, owner, NOW)
	at := later(NOW, 50 * tc.NANOS_PER_MILLI)
	testing.expect_value(t, run_renew(db, owner, TTL_NANOS, at), "")
	sample := Run_Guard_Measurement{ordinal = 1, idle_ms = {known = true, value = 50}}
	for _ in 0 ..< 2 {
		observed, problem, _ := run_guard_checkpoint(db, owner, sample, at)
		testing.expect_value(t, problem, "")
		testing.expect(t, !observed.interrupt)
	}
	policy_record_prefix(t, db, owner, at, "second")
	_, old_sample, _ := run_guard_checkpoint(db, owner, sample, at)
	testing.expect(t, old_sample != "")
	receipt := policy_complete(t, db, owner, at)
	testing.expect_value(t, receipt.status, tc.Session_Status.Completed)
	testing.expect_value(t, receipt.task_state, "needsDecision")
	testing.expect_value(t, integer(t, db, `SELECT count(*) FROM work_evidence
		WHERE json_extract(payload_json,'$.code') IS 'inactivity' AND json_extract(payload_json,'$.progressOrdinal') IS 1`), 1)
	testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_decisions"), 1)
	testing.expect_value(t, decide_task(db, {task = "done", principal = "operator", decision_id = "warn-consent",
		expected = 3, choice = .Accept}, at), "completion is not satisfied")
}

@(test)
run_policy_convergence_only_rerun_counts_every_judgment :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)

	for visits in 0 ..< 3 {
		f := fixture_open(t)
		defer fixture_close(f)
		db := f.database
		policy_fixture_task(t, db, `{"onViolation":"warn","convergence":{"maxGateVisits":1}}`,
			`{"gates":[{"id":"g","stepId":"one","required":true}],"verification":[],"acceptance":[],"requiresHumanAccept":true}`)
		owner, failure := run_admit(db, request(t, db, "done", "converge", TTL_NANOS), NOW)
		if !testing.expect(t, failure == "", failure) {return}
		deliver_fixture(t, db, owner, NOW)
		policy_record_prefix(t, db, owner, NOW)
		{
			writer := Db{allocator = context.allocator}
			defer db_close(&writer)
			testing.expect(t, db_open(&writer, db, OPEN_READWRITE))
			for judgment in 0 ..< visits {
				testing.expect(t, run(&writer, `INSERT INTO work_evidence VALUES('fixture-gate-'||?1,?2,?3,
					json_object('kind','gate','payload',json_object('gateId','g','stepId','one','stepExecutionId','first',
					'decision',?4,'blockingFindingCount',0)))`, {i64(judgment), owner.task, owner.session,
					"accepted" if judgment == 0 else "rejected"}, 1), writer.failed)
			}
		}
		settled := policy_complete(t, db, owner, NOW)
		testing.expect_value(t, settled.task_state, "needsDecision")
		testing.expect_value(t, decide_task(db, {task = "done", principal = "operator", decision_id = "convergence-rerun",
			expected = 3, choice = .Rerun}, NOW), "")
		before := settlement_rows(t, db)
		next := request(t, db, "done", "converge-next", TTL_NANOS)
		next.expected_version = 4
		rerun, message := run_admit(db, next, NOW)
		switch visits {
		case 0:
			testing.expect_value(t, message, "task guard evidence unavailable")
		case 1:
			testing.expect_value(t, message, "")
			testing.expect_value(t, rerun.generation, 2)
		case 2:
			testing.expect_value(t, message, "task guard exhausted")
		}
		if visits != 1 {testing.expect_value(t, settlement_rows(t, db), before)}
	}
}

@(test)
run_policy_queue_interruption_and_report_have_distinct_session_status :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)

	for queue in ([]bool{true, false}) {
		f := fixture_open(t)
		defer fixture_close(f)
		db := f.database
		policy_fixture_task(t, db, `{"onViolation":"warn","budget":{"maxWallClockMs":50}}`, PLAIN_COMPLETION)
		owner, failure := run_admit(db, request(t, db, "done", "status", TTL_NANOS), NOW)
		if !testing.expect(t, failure == "", failure) {return}
		at := later(NOW, 50 * tc.NANOS_PER_MILLI)
		receipt: Run_Receipt
		if queue {
			deliver_fixture(t, db, owner, at)
			observed, stopped, _ := run_guard_checkpoint(db, owner, {wall_ms = {known = true, value = 50}}, at)
			if !testing.expect(t, stopped == "" && observed.interrupt, stopped) {return}
			testing.expect_value(t, run_mark_stopped(db, owner, at), "")
			receipt, failure, _ = run_settle(db, owner, at, guard = &observed)
			testing.expect_value(t, failure, "")
			testing.expect_value(t, receipt.status, tc.Session_Status.Failed)
			testing.expect_value(t, receipt.failure, "budgetExceeded")
			testing.expect_value(t, integer(t, db, "SELECT count(*) FROM workflow_runtime_executions"), 0)
		} else {
			deliver_fixture(t, db, owner, NOW)
			policy_record_prefix(t, db, owner, NOW)
			receipt = policy_complete(t, db, owner, at)
			testing.expect_value(t, receipt.status, tc.Session_Status.Completed)
			testing.expect_value(t, receipt.failure, "")
			testing.expect_value(t, integer(t, db, "SELECT count(*) FROM workflow_runtime_executions"), 1)
		}
		testing.expect_value(t, receipt.task_state, "failed")
		testing.expect_value(t, tc.run_exit_code(receipt.status, receipt.failure, false, false, false), 1 if queue else 0)
		testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_decisions WHERE json_extract(payload_json,'$.kind.kind')='stop'"), 1)
	}
}

@(test)
run_policy_live_inactivity_checks_lease_cancel_and_ask_director :: proc(t: ^testing.T) {
	arena_storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&arena_storage) == nil) {return}
	defer virtual.arena_destroy(&arena_storage)
	context.allocator = virtual.arena_allocator(&arena_storage)
	for mode in ([]string{"askDirector", "cancel", "expired"}) {
		f := fixture_open(t)
		defer fixture_close(f)
		db := f.database
		policy_fixture_task(t, db, `{"onViolation":"askDirector","inactivity":{"stallTimeoutMs":50,"monitorIntervalMs":10,
			"heartbeatBackends":["local"]}}`, PLAIN_COMPLETION)
		owner, failure := run_admit(db, request(t, db, "done", "decision", TTL_NANOS), NOW)
		if !testing.expect(t, failure == "", failure) {return}
		deliver_fixture(t, db, owner, NOW)
		testing.expect_value(t, run_record(db, owner, {session = owner.session, status = .Running}, NOW), "")
		testing.expect_value(t, run_child(db, owner, "child", owner.session, "w", NOW), "")
		testing.expect_value(t, run_record(db, owner, {session = "child", status = .Running,
			payload = `{"executionId":"child-first","stepId":"one","backend":"local","status":"completed"}`}, NOW), "")
		at := later(NOW, 50 * tc.NANOS_PER_MILLI)
		observed, stopped, _ := run_guard_checkpoint(db, owner, {ordinal = 1, idle_ms = {known = true, value = 50}}, at)
		if !testing.expect(t, stopped == "" && observed.interrupt, stopped) {return}
		testing.expect_value(t, run_mark_stopped(db, owner, at), "")
		want := tc.Run_Refusal.None
		switch mode {
		case "cancel":
			execute_one(t, db, "INSERT INTO work_cancellations VALUES('session-decision',1,0,'cancel')")
			want = .Cancellation_Pending
		case "expired":
			at = later(NOW, TTL_NANOS)
			want = .Lease_Lost
		}
		receipt, settle_error, refusal := run_settle(db, owner, at, guard = &observed)
		testing.expect_value(t, refusal, want)
		if want == .None {
			testing.expect_value(t, settle_error, "")
			testing.expect_value(t, receipt.status, tc.Session_Status.Failed)
			testing.expect_value(t, receipt.failure, "stalled")
			testing.expect_value(t, receipt.task_state, "needsDecision")
			testing.expect_value(t, integer(t, db, `SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id='child'
				AND json_extract(header_json,'$.status')='cancelled'`), 1)
		} else {
			testing.expect(t, settle_error != "" && receipt == {})
			testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_leases WHERE state='active'"), 1)
			testing.expect_value(t, integer(t, db, `SELECT count(*) FROM work_evidence WHERE json_extract(payload_json,'$.kind')='sessionOutcome'`), 0)
		}
		testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_decisions WHERE json_extract(payload_json,'$.kind.kind')='stop'"), 0)
		testing.expect_value(t, integer(t, db, "SELECT count(*) FROM work_pending_reservations"), 0)
	}
}
