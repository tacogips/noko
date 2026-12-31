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

// Human authorization comes from completion evidence read by this writer.
@(private = "file")
accept_clear :: proc(db: ^Db, task: string, row: ^Task_Row, attempt: ^Attempt_Row) -> (bool, string) {
	stored, parsed := tc.json_parse(row.payload, db.allocator)
	if !parsed {return false, "invalid task payload"}
	typed, decoded := tc.decode_record(stored, .Task, db.allocator)
	if !decoded {return false, "invalid task payload"}
	observed, bound := policy_attempt(db, task, attempt^)
	if !bound {return false, ""}
	outcome, _ := tc.json_get(observed, "outcome")
	input, read := task_policy_facts(db, task, stored, attempt.session, outcome, .Human)
	if !read {return false, db_message(db)}
	policy, supported := tc.run_policy(stored)
	if !supported {return false, ""}
	if input.fresh_projection {
		corrupt, checked := one_integer(db, `SELECT count(*) FROM work_evidence
			WHERE task_id=?1 AND session_id=?2 AND CASE WHEN json_valid(payload_json) THEN
			json_extract(payload_json,'$.kind') IS 'sessionOutcome' AND json_extract(payload_json,'$.gateHistory') IS 'corrupt'
			ELSE 0 END`, {task, attempt.session})
		if !checked {return false, db_message(db)}
		if corrupt != 0 {return false, ""}
		if policy.max_wall_ms.enabled {
			if !stored_guard_wall_usage(db, task, attempt.session, attempt.id, &input.current) {
				return false, POLICY_EVIDENCE_UNVERIFIED
			}
		}
		if policy.monitors_local || policy.max_wall_ms.enabled {
			unknown, readable := one_integer(db, `SELECT count(*) FROM work_evidence
				WHERE task_id=?1 AND session_id=?2 AND CASE WHEN json_valid(payload_json) THEN
					json_extract(payload_json,'$.kind') IS 'guardEvidenceUnavailable'
					AND json_extract(payload_json,'$.attemptId') IS ?3
					AND ((?4=1 AND json_extract(payload_json,'$.fact') IS 'inactivity')
					OR (?5=1 AND json_extract(payload_json,'$.fact') IS 'wallClock')) ELSE 0 END`,
				{task, attempt.session, attempt.id, i64(policy.monitors_local), i64(policy.max_wall_ms.enabled)})
			if !readable {return false, db_message(db)}
			if unknown != 0 {return false, ""}
		}
	} else if !policy.active {
		input.task = typed
		return tc.acceptance_clear(input, db.allocator), ""
	}
	assessment := tc.assess_run(input, .Human, db.allocator)
	facts := assessment.completion
	return assessment.validity == .Valid && len(assessment.missing) == 0 &&
		len(assessment.violations) == 0 && facts.completed && facts.gates_clear &&
		facts.verifications_clear && facts.findings_clear && facts.criteria_clear, ""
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
