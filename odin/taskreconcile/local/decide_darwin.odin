#+build darwin
package reconcilestore

// The storage side of `noko task decide`, including the completion and guard
// evidence read inside the same immediate transaction.

import tr ".."
import tc "../../taskcommand"

@(private = "file")
TRANSITION_CONFLICT :: "task transition conflict"

Decide_Input :: struct {
	task, principal, decision_id: string,
	expected:                     u64,
	choice:                       tc.Choice,
}

@(private = "file")
Attempt_Row :: struct {
	id, session, state, payload:     string,
	generation, superseded_by_fence: i64,
}

@(private = "file")
latest_attempt :: proc(db: ^Db, task: string) -> (row: Attempt_Row, found, ok: bool) {
	stmt := prepare(db, "SELECT attempt_id,session_id,state,payload_json,generation,COALESCE(superseded_by_fence,-1) FROM work_attempts WHERE task_id=?1 ORDER BY generation DESC LIMIT 1", {task}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == STEP_DONE {return {}, false, true}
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
	return row, true, true
}

// The verified stored session. A missing or unverifiable one is not loaded.
@(private = "file")
session_facts :: proc(db: ^Db, id: string) -> (out: tc.Session_Facts) {
	for table in ([]string{"workflow_runtime_snapshots", "workflow_runtime_executions", "workflow_runtime_payloads"}) {
		present, ok := has_table(db, table)
		if !ok || !present {return}
	}
	session, loaded := load_session(db, id)
	if !loaded {return}
	executions := make([]tc.Json, len(session.payloads), db.allocator)
	for payload, i in session.payloads {
		parsed, ok := tc.json_parse(payload, db.allocator)
		if !ok {return}
		executions[i] = parsed
	}
	header, read := one_text(db, "SELECT json_array(COALESCE(json_extract(header_json,'$.createdAt'),''),COALESCE(json_extract(header_json,'$.failureKind'),'')) FROM workflow_runtime_snapshots WHERE session_id=?1", {id})
	if !read {return}
	fields, parsed := tc.json_parse(header, db.allocator)
	if !parsed || len(fields.items) != 2 {return}
	out = {loaded = true, status = session.status, failure_kind = fields.items[1].text, executions = executions}
	created, timed := tr.parse_rfc3339(fields.items[0].text)
	if timed && !tr.before(session.updated, created) {
		seconds := session.updated.seconds - created.seconds
		nanos := i64(session.updated.nanos) - i64(created.nanos)
		if nanos < 0 {
			seconds -= 1
			nanos += tr.NANOS_PER_SECOND
		}
		out.timed, out.duration_ms = true, u64(seconds * 1000 + nanos / 1_000_000)
	}
	return
}

// Rows of a query whose single column is a JSON array of texts.
@(private = "file")
tuples :: proc(db: ^Db, sql: cstring, args: []Arg, width: int) -> (rows: [][]tc.Json, ok: bool) {
	texts := text_rows(db, sql, args) or_return
	out := make([][]tc.Json, len(texts), db.allocator)
	for text, i in texts {
		row := tc.json_parse(text, db.allocator) or_return
		if len(row.items) != width {return}
		out[i] = row.items
	}
	return out, true
}

// Whether completion and guard evidence admit a human acceptance.
@(private = "file")
accept_clear :: proc(db: ^Db, task: string, row: ^Task_Row, attempt: ^Attempt_Row) -> (admitted: bool, message: string) {
	stored, parsed := tc.json_parse(row.payload, db.allocator)
	if !parsed {return false, "invalid task payload"}
	typed, decoded := tc.decode_record(stored, .Task, db.allocator)
	if !decoded {return false, "invalid task payload"}
	observed, valid := tc.json_parse(attempt.payload, db.allocator)
	if !valid {return false, ""}
	input := tc.Acceptance_Input{task_id = task, task = typed}
	input.outcome, _ = tc.json_get(observed, "outcome")

	read: bool
	if present, ok := has_table(db, "work_evidence"); !ok {
		return false, db_message(db)
	} else if present {
		input.evidence, read = text_rows(db, "SELECT payload_json FROM work_evidence WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.kind') IN ('gate','verification') ORDER BY rowid", {task, attempt.session})
		if !read {return false, db_message(db)}
	}
	if present, ok := has_table(db, "work_findings"); !ok {
		return false, db_message(db)
	} else if present {
		rows, listed := tuples(db, "SELECT json_array(id,payload_json) FROM work_findings WHERE task_id=?1 ORDER BY id", {task}, 2)
		if !listed {return false, db_message(db)}
		input.findings = make([]tc.Row_Text, len(rows), db.allocator)
		for fields, i in rows {input.findings[i] = {fields[0].text, fields[1].text}}
	}

	current, earlier := tc.acceptance_needs(typed)
	if current {
		input.current = session_facts(db, attempt.session)
		decisions, listed := tuples(db, "SELECT json_array(id,payload_json) FROM work_decisions WHERE task_id=?1 ORDER BY id", {task}, 2)
		if !listed {return false, db_message(db)}
		input.decisions = make([]tc.Row_Text, len(decisions), db.allocator)
		for fields, i in decisions {input.decisions[i] = {fields[0].text, fields[1].text}}
		attempts, attempts_read := tuples(db, "SELECT json_array(COALESCE(attempt_id,''),session_id,COALESCE(payload_json,'')) FROM work_attempts WHERE task_id=?1 AND session_id<>?2 ORDER BY generation,attempt_id", {task, attempt.session}, 3)
		if !attempts_read {return false, db_message(db)}
		input.prior = make([]tc.Prior_Attempt, len(attempts), db.allocator)
		for fields, i in attempts {
			input.prior[i] = {id = fields[0].text, session = fields[1].text, payload = fields[2].text}
			if earlier {input.prior[i].stored = session_facts(db, fields[1].text)}
		}
	}
	// A statement that failed while reading evidence is a store error.
	if db.failed != "" {return false, db.failed}
	return tc.acceptance_clear(input, db.allocator), ""
}

decide_task :: proc(database: string, input: Decide_Input, now: tr.Instant, allocator := context.allocator) -> (message: string) {
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := writer_begin(&w, database); failure != "" {return failure}
	db := &w.db

	attempt, attempted, attempt_read := latest_attempt(db, input.task)
	if !attempt_read {return db_message(db)}
	if !attempted {return "attempt not found"}
	row, found, read := task_row(db, input.task)
	if !read {return db_message(db)}
	if !found {return "task not found"}
	if !row.consistent {return TRANSITION_CONFLICT}

	cancelling, cancel_ok := one_integer(db, "SELECT count(*) FROM work_cancellations WHERE session_id=?1 AND (pending<>0 OR pending_handover<>0)", {attempt.session})
	if !cancel_ok {return db_message(db)}
	facts := tc.Facts{
		needs_decision = row.state == "needsDecision",
		version = row.version,
		expected = input.expected,
		fence = row.fence,
		superseded_by_fence = attempt.superseded_by_fence,
		reconciled = attempt.state == "reconciled",
		cancel_pending = cancelling != 0,
	}
	if input.choice != .Cancel {
		others, others_ok := one_integer(db, "SELECT count(*) FROM work_attempts WHERE task_id=?1 AND generation>=?2 AND attempt_id<>?3", {input.task, attempt.generation, attempt.id})
		active, active_ok := one_integer(db, "SELECT (SELECT count(*) FROM work_attempts WHERE task_id=?1 AND state IN ('prepared','running')) + (SELECT count(*) FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.task_id=?1 AND l.state='active')", {input.task})
		reserved, reserved_ok := one_integer(db, "SELECT count(*) FROM work_pending_reservations WHERE task_id=?1 AND consumed=0", {input.task})
		if !others_ok || !active_ok || !reserved_ok {return db_message(db)}
		facts.latest, facts.busy, facts.reserved = others == 0, active != 0, reserved != 0
		if input.choice == .Accept && facts.needs_decision {
			admitted, unreadable := accept_clear(db, input.task, &row, &attempt)
			if unreadable != "" {return unreadable}
			facts.accept_clear = admitted
		}
	}

	verdict := tc.decide(input.choice, facts)
	if verdict.refusal != .None {return tc.refusal_message(verdict.refusal)}

	if verdict.effect == .Cancel_Request {
		if !run(db, "INSERT INTO work_cancellations(session_id,pending,pending_handover,cancellation_kind) VALUES(?1,1,0,'cancel') ON CONFLICT(session_id) DO UPDATE SET pending=1,pending_handover=0,cancellation_kind='cancel' WHERE work_cancellations.pending=0 AND work_cancellations.pending_handover=0", {attempt.session}, 1) {
			return db_message(db)
		}
		return writer_commit(&w)
	}

	used, used_ok := one_integer(db, "SELECT count(*) FROM work_decisions WHERE id=?1", {input.decision_id})
	if !used_ok {return db_message(db)}
	if used != 0 {return "decision id conflict"}
	kind := `{"kind":"accept"}`
	if input.choice == .Reject {
		kind = `{"kind":"reject","reason":""}`
	} else if input.choice == .Rerun {
		kind = `{"kind":"rerun","from_step_id":null}`
	}
	stamp_buf: [tr.TIMESTAMP_BYTES]u8
	stamp := tr.format_rfc3339(now, .Millis, &stamp_buf)
	state := tc.effect_state(verdict.effect)
	written := run(db, "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('id',?1,'task_id',?2,'attempt_id',?4,'producer','human','kind',json(?5),'reason',?6,'caused_by',json('[]'),'created_at',?7))",
			{input.decision_id, input.task, attempt.session, attempt.id, kind, input.principal, stamp}, 1) &&
		run(db, "INSERT INTO work_decision_applications(decision_id,payload_json) VALUES(?1,json_object('attemptId',?2,'fromVersion',?3,'taskId',?4,'toVersion',?5))",
			{input.decision_id, attempt.id, row.version, input.task, verdict.version}, 1) &&
		run(db, "UPDATE work_tasks SET state=?3,version=?4,payload_json=json_set(payload_json,'$.state',?3,'$.version',?4) WHERE id=?1 AND version=?2 AND fence=?5",
			{input.task, row.version, state, verdict.version, verdict.fence}, 1)
	if !written {return db_message(db)}
	return writer_commit(&w)
}
