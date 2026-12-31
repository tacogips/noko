#+build darwin
package reconcilestore

// The shared reads and write transaction of `noko task list|show|run|answer|decide`
// (docs/migration/noko-task-command-parity.md). Results are owned by the caller
// allocator, which must be an arena. A nonempty message is a failure and the
// transaction of a write is then rolled back.

import "core:sys/posix"
import tr ".."
import st "../../runstore"
import tc "../../taskcommand"

// Stored task payloads in ascending id order. An empty id selects every task. A
// missing database or table is an empty result. Nothing is written.
read_tasks :: proc(database, id: string, allocator := context.allocator) -> (payloads: []string, message: string) {
	db := Db{allocator = allocator}
	defer db_close(&db)
	absent, failed := read_open(&db, database)
	if absent || failed != "" {return nil, failed}
	present, ok := has_table(&db, "work_tasks")
	if !ok {return nil, db_message(&db)}
	if !present {return nil, ""}
	rows, read := text_rows(&db, "SELECT payload_json FROM work_tasks WHERE ?1='' OR id=?1 ORDER BY id", {id})
	if !read {return nil, db_message(&db)}
	return rows, ""
}

// A read-only connection to a compatible store. Nothing is created.
@(private)
read_open :: proc(db: ^Db, database: string) -> (absent: bool, message: string) {
	located, status := locate(database, db.allocator)
	switch status {
	case .Absent:
		return true, ""
	case .Refused:
		return false, UNSAFE_STORE
	case .Found:
	}
	defer posix.close(posix.FD(located.directory))
	name, flags := database, OPEN_READONLY | OPEN_NOFOLLOW
	if !located.has_log {
		name, flags = immutable_uri(database, db.allocator), OPEN_READONLY | OPEN_URI
	}
	if !db_open(db, name, flags) {return false, db_message(db)}
	if !same_file(database, located, db.allocator) {return false, UNSAFE_STORE}
	return false, generation_message(db)
}

// One owned immediate transaction. It must stay at a stable address.
@(private)
Writer :: struct {
	located:           Located,
	owner:             st.Owner,
	token:             u64,
	db:                Db,
	open, held, begun: bool,
	database:          string,
}

@(private)
writer_begin :: proc(w: ^Writer, database: string) -> string {
	located, status := locate(database, w.db.allocator)
	if status == .Absent {return "work store not found"}
	if status != .Found {return UNSAFE_STORE}
	w.located, w.open, w.database = located, true, database
	token, held := st.acquire(&w.owner, located.directory, located.device, located.directory_ino)
	if held.reason != .None {
		return OWNER_BUSY if held.reason == .Busy else "work store ownership refused"
	}
	w.token, w.held = token, true
	if !db_open(&w.db, database, OPEN_READWRITE | OPEN_NOFOLLOW) {return db_message(&w.db)}
	if !same_file(database, located, w.db.allocator) {return UNSAFE_STORE}
	if wrong := generation_message(&w.db); wrong != "" {return wrong}
	if !run(&w.db, "PRAGMA foreign_keys=ON") || !run(&w.db, "BEGIN IMMEDIATE") {return db_message(&w.db)}
	w.begun = true
	present, ok := has_table(&w.db, "work_tasks")
	if !ok {return db_message(&w.db)}
	return "" if present else "work store not found"
}

@(private)
writer_commit :: proc(w: ^Writer) -> string {
	if st.owner_bound(&w.owner, w.token) != .None || !same_file(w.database, w.located, w.db.allocator) {
		return "work store ownership lost"
	}
	if !run(&w.db, "COMMIT") {return db_message(&w.db)}
	w.begun = false
	return ""
}

@(private)
writer_end :: proc(w: ^Writer) {
	_ = writer_end_checked(w)
}

// An unsuccessful COMMIT is a rollback only after SQLite confirms it.
// Release all resources even if one cleanup operation fails.
@(private)
writer_end_checked :: proc(w: ^Writer) -> bool {
	ok := true
	if w.begun {
		if !run(&w.db, "ROLLBACK") {ok = false}
		w.begun = false
	}
	if w.db.handle != nil {
		if sqlite3_close(w.db.handle) != 0 {ok = false}
		w.db.handle = nil
	}
	if w.held {
		if st.close(&w.owner, w.token).reason != .None {ok = false}
		w.held = false
	}
	if w.open {
		if posix.close(posix.FD(w.located.directory)) != .OK {ok = false}
		w.open = false
	}
	return ok
}

@(private)
Task_Row :: struct {
	version, fence: i64,
	state, payload: string,
	consistent:     bool, // indexed columns and payload agree
}

@(private)
task_row :: proc(db: ^Db, id: string) -> (row: Task_Row, found, ok: bool) {
	stmt := prepare(db, "SELECT version,fence,state,payload_json,COALESCE(json_extract(payload_json,'$.id') IS id AND json_extract(payload_json,'$.version') IS version AND json_extract(payload_json,'$.fence') IS fence AND json_extract(payload_json,'$.state') IS state,0) FROM work_tasks WHERE id=?1", {id}) or_return
	finalized := false
	defer if !finalized {_ = sqlite3_finalize(stmt)}
	rc := sqlite3_step(stmt)
	if rc == STEP_DONE {
		close := sqlite3_finalize(stmt)
		finalized = true
		if close != 0 {db_note(db)}
		return {}, false, close == 0
	}
	if rc != STEP_ROW {
		db_note(db)
		return
	}
	row.version = column_integer(stmt, 0) or_return
	row.fence = column_integer(stmt, 1) or_return
	row.state = column_string(db, stmt, 2) or_return
	row.payload = column_string(db, stmt, 3) or_return
	agrees := column_integer(stmt, 4) or_return
	row.consistent = agrees == 1
	done := sqlite3_step(stmt)
	close := sqlite3_finalize(stmt)
	finalized = true
	if close != 0 || (done != STEP_DONE && done != STEP_ROW) {db_note(db)}
	if close != 0 || done != STEP_DONE {return {}, false, false}
	return row, true, true
}

@(private)
Attempt_Row :: struct {
	id, session, state, payload:     string,
	launch_phase:                    string,
	generation, superseded_by_fence: i64,
}

@(private)
latest_attempt :: proc(db: ^Db, task: string) -> (row: Attempt_Row, found, ok: bool) {
	stmt := prepare(db, "SELECT attempt_id,session_id,state,payload_json,generation,COALESCE(superseded_by_fence,-1),COALESCE(launch_phase,'') FROM work_attempts WHERE task_id=?1 ORDER BY generation DESC,attempt_id DESC LIMIT 1", {task}) or_return
	finalized := false
	defer if !finalized {_ = sqlite3_finalize(stmt)}
	rc := sqlite3_step(stmt)
	if rc == STEP_DONE {
		close := sqlite3_finalize(stmt)
		finalized = true
		if close != 0 {db_note(db)}
		return {}, false, close == 0
	}
	if rc != STEP_ROW {
		db_note(db)
		return
	}
	row.id = column_string(db, stmt, 0) or_return
	row.session = column_string(db, stmt, 1) or_return
	row.state = column_string(db, stmt, 2) or_return
	row.payload = column_string(db, stmt, 3) or_return
	row.generation = column_integer(stmt, 4) or_return
	row.superseded_by_fence = column_integer(stmt, 5) or_return
	row.launch_phase = column_string(db, stmt, 6) or_return
	done := sqlite3_step(stmt)
	close := sqlite3_finalize(stmt)
	finalized = true
	if close != 0 || (done != STEP_DONE && done != STEP_ROW) {db_note(db)}
	if close != 0 || done != STEP_DONE {return {}, false, false}
	return row, true, true
}

// The automatic completion rule of `run` settlement. It admits only a completed
// outcome of a task that declares no gate, verification, criterion or guard and
// has no finding. Anything else is left for `decide --accept`, which evaluates
// the recorded evidence.
@(private)
plain_accept_clear :: proc(db: ^Db, task: string, row: ^Task_Row, attempt: ^Attempt_Row) -> (admitted, ok: bool) {
	plain := one_integer(db, `SELECT COALESCE(json_array_length(?1,'$.completion.gates'),0)=0 AND COALESCE(json_array_length(?1,'$.completion.verification'),0)=0 AND COALESCE(json_array_length(?1,'$.completion.acceptance'),0)=0 AND json_extract(?1,'$.guard.budget') IS NULL AND json_extract(?1,'$.guard.convergence') IS NULL AND json_extract(?1,'$.guard.inactivity') IS NULL AND COALESCE(json_extract(?2,'$.outcome.sessionStatus')='completed',0)`, {row.payload, attempt.payload}) or_return
	findings := has_table(db, "work_findings") or_return
	if findings {
		count := one_integer(db, "SELECT count(*) FROM work_findings WHERE task_id=?1", {task}) or_return
		if count != 0 {return false, true}
	}
	return plain == 1, true
}

// `decide` for the CLI. A reject or rerun of a task left running by a fenced
// owner reconciles that attempt and records the decision in one transaction.
// Every other case is decide_task.
decide_recovering :: proc(database: string, input: Decide_Input, now: tr.Instant, allocator := context.allocator) -> (message: string) {
	if input.choice == .Reject || input.choice == .Rerun {
		orphaned, outcome := decide_orphan(database, input, now, allocator)
		if orphaned {return outcome}
	}
	return decide_task(database, input, now, allocator)
}

// handled is false, with nothing written, when there is no fenced owner to
// recover. A refused decision rolls the reconciliation back.
@(private = "file")
decide_orphan :: proc(database: string, input: Decide_Input, now: tr.Instant, allocator := context.allocator) -> (handled: bool, message: string) {
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if wrong := writer_begin(&w, database); wrong != "" {return true, wrong}
	db := &w.db

	attempt, attempted, attempt_read := latest_attempt(db, input.task)
	if !attempt_read {return true, db_message(db)}
	row, found, read := task_row(db, input.task)
	if !read {return true, db_message(db)}
	if !attempted || !found || !row.consistent {return}

	cancelling, a := one_integer(db, "SELECT count(*) FROM work_cancellations WHERE session_id=?1 AND (pending<>0 OR pending_handover<>0)", {attempt.session})
	newer, b := one_integer(db, "SELECT count(*) FROM work_attempts WHERE task_id=?1 AND generation>=?2 AND attempt_id<>?3", {input.task, attempt.generation, attempt.id})
	leased, c := one_integer(db, "SELECT count(*) FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.task_id=?1 AND l.state='active'", {input.task})
	if !a || !b || !c {return true, db_message(db)}
	if !tc.recoverable({
		running = row.state == "running",
		terminal = newer == 0 && attempt.state == "terminal",
		fenced = attempt.launch_phase == "fenced",
		superseded_by_fence = attempt.superseded_by_fence,
		task_fence = row.fence,
		leased = leased != 0,
		cancel_pending = cancelling != 0,
	}) {
		return
	}
	successor, checked := successor_custody_present(db, attempt.session)
	if !checked || successor {return true, REGISTRATION_UNVERIFIED}
	if !reconcile_fenced(db, input.task, attempt.session, "needsDecision") {return true, db_message(db)}

	active, d := one_integer(db, "SELECT count(*) FROM work_attempts WHERE task_id=?1 AND state IN ('prepared','running')", {input.task})
	reserved, e := one_integer(db, "SELECT count(*) FROM work_pending_reservations WHERE task_id=?1 AND consumed=0", {input.task})
	if !d || !e {return true, db_message(db)}
	// Recovery established the latest, unleased and uncancelled attempt.
	verdict := tc.decide(input.choice, {
		needs_decision = true,
		version = row.version,
		expected = input.expected,
		fence = row.fence,
		superseded_by_fence = attempt.superseded_by_fence,
		reconciled = true,
		latest = true,
		busy = active != 0,
		reserved = reserved != 0,
	})
	if verdict.refusal != .None {return true, tc.refusal_message(verdict.refusal)}

	used, f := one_integer(db, "SELECT count(*) FROM work_decisions WHERE id=?1", {input.decision_id})
	if !f {return true, db_message(db)}
	if used != 0 {return true, "decision id conflict"}
	kind := `{"kind":"reject","reason":""}` if input.choice == .Reject else `{"kind":"rerun","from_step_id":null}`
	stamp_buf: [tr.TIMESTAMP_BYTES]u8
	stamp := tr.format_rfc3339(now, .Millis, &stamp_buf)
	state := tc.effect_state(verdict.effect)
	written := run(db, "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('id',?1,'task_id',?2,'attempt_id',?4,'producer','human','kind',json(?5),'reason',?6,'caused_by',json('[]'),'created_at',?7))",
			{input.decision_id, input.task, attempt.session, attempt.id, kind, input.principal, stamp}, 1) &&
		run(db, "INSERT INTO work_decision_applications(decision_id,payload_json) VALUES(?1,json_object('attemptId',?2,'fromVersion',?3,'taskId',?4,'toVersion',?5))",
			{input.decision_id, attempt.id, row.version, input.task, verdict.version}, 1) &&
		run(db, "UPDATE work_tasks SET state=?3,version=?4,payload_json=json_set(payload_json,'$.state',?3,'$.version',?4) WHERE id=?1 AND version=?2 AND fence=?5",
			{input.task, row.version, state, verdict.version, verdict.fence}, 1)
	if !written {return true, db_message(db)}
	return true, writer_commit(&w)
}
