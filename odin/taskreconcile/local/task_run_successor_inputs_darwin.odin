#+build darwin
package reconcilestore

import "core:sys/posix"
import tc "../../taskcommand"

// Read-only preparation. The same reads must be repeated under the writer
// before spending a grant. All strings and JSON borrow the caller's arena.
Run_Successor_Source :: struct {
	task, attempt, session, handover, handover_digest: string,
	task_payload, host_pin, intent_pin, manifest: string,
	report_body, report_signature, snapshot: string,
	reservation, reservation_payload, decision_payload, evidence_payload: string,
	workflow, variables, resume, remaining: string,
	version, fence: i64,
	prefix_visits, suffix_visits: int,
}

@(private = "file")
RUN_SUCCESSOR_COUNTER_ROOM :: 1 + tc.RUN_COUNTER_HEADROOM

@(private)
SUCCESSOR_SOURCE_UNVERIFIED :: "task successor source could not be verified"

run_successor_source :: proc(database, task, session, handover: string, allocator := context.allocator) -> (Run_Successor_Source, string) {
	db := Db{allocator = allocator}
	defer db_close(&db)
	store, status := locate(database, allocator)
	if status != .Found {return {}, SUCCESSOR_SOURCE_UNVERIFIED}
	defer _ = posix.close(posix.FD(store.directory))
	absent, failed := read_open(&db, database)
	if failed != "" {return {}, failed}
	if absent || !run(&db, "BEGIN") {return {}, SUCCESSOR_SOURCE_UNVERIFIED}
	source, verified := read_successor_source(&db, store, task, session, handover)
	if !verified || !same_file(database, store, allocator) {return {}, SUCCESSOR_SOURCE_UNVERIFIED}
	return source, ""
}

@(private)
read_successor_source :: proc(db: ^Db, store: Located, task, session, handover: string, destination := "", terminal := false) -> (result: Run_Successor_Source, ok: bool) {
	if task == "" || session == "" || handover == "" {return}
	row, found, read := task_row(db, task)
	live := destination != ""
	if !read || !found || !row.consistent || len(row.payload) > LOCAL_REPORT_LIMIT ||
	   row.state != ("succeeded" if terminal else "running" if live else "scheduled") {return}
	inputs := report_inputs(db, store, session) or_return
	if inputs.task != task || inputs.phase != "reported" {return}
	host_pin := run_local_host_pin(db, store) or_return
	intent_pin := run_intent_pin(db, inputs.intent) or_return
	binding := tc.json_parse(inputs.binding, db.allocator) or_return
	host := tc.json_string(binding, "localHost") or_return
	intent := tc.json_string(binding, "intentDigest") or_return
	if !tc.successor_host_matches(host, host_pin) || intent != intent_pin {return}

	report := verify_run_report(db, inputs) or_return
	if report.handover != handover || !published_run_report(db, inputs, report, false) ||
	   report.next_version > tc.MAX_COUNTER - RUN_SUCCESSOR_COUNTER_ROOM ||
	   report.next_fence > tc.MAX_COUNTER - tc.RUN_COUNTER_HEADROOM ||
	   row.version != report.next_version + 1 + i64(live) + i64(terminal) ||
	   row.fence != report.next_fence + i64(live) + i64(terminal) {return}
	if !exact_successor_predecessor(db, inputs, report, destination) {return}
	if !terminal {
		task_json := tc.json_parse(row.payload, db.allocator) or_return
		workflow_plan := tc.json_get(task_json, "plan") or_return
		workflow := tc.json_get(workflow_plan, "workflow") or_return
		scope := tc.scope_of(workflow) or_return
		if !verify_in_process_tree(db, inputs.name, scope, inputs.manifest) {return}
		policy := successor_policy(db, row.payload, task) or_return
		complete := successor_completion_allowed(db, row, task) or_return
		if !complete || !policy.dependencies_met || !policy.local_placement || !policy.guard_supported ||
		   (!live && (policy.busy || policy.cancel_pending)) {return}
	}
	snapshot := read_run_suspension(db, inputs) or_return
	prefix_visits, suffix_visits := successor_path(db, inputs, snapshot) or_return

	packet := tc.json_parse(report.packet, db.allocator) or_return
	reason := tc.json_get(packet, "reason") or_return
	kind := tc.json_string(reason, "kind") or_return
	if kind != "userInputRequired" {return}
	question := tc.json_get(reason, "question") or_return
	id := tc.json_string(question, "id") or_return
	if id == "" {return}
	scheduled_version := report.next_version + 1
	answer := read_successor_answer(db, inputs, report, packet, id, scheduled_version, live) or_return
	task_payload := row.payload
	if live {
		task_payload = one_text(db, `SELECT json_set(?1,'$.state','scheduled','$.version',?2,'$.fence',?3)`,
			{row.payload, scheduled_version, report.next_fence}) or_return
	}
	return {
		task = task, attempt = inputs.attempt, session = session, handover = handover, handover_digest = report.digest,
		task_payload = task_payload, host_pin = host_pin, intent_pin = intent_pin, manifest = inputs.manifest,
		report_body = report.body, report_signature = inputs.signature, snapshot = snapshot.header,
		reservation = answer.reservation, reservation_payload = answer.reservation_payload,
		decision_payload = answer.decision_payload, evidence_payload = answer.evidence_payload,
		workflow = inputs.name, variables = snapshot.variables, resume = snapshot.resume, remaining = snapshot.remaining,
		version = scheduled_version, fence = report.next_fence, prefix_visits = prefix_visits, suffix_visits = suffix_visits,
	}, true
}

@(private = "file")
exact_successor_predecessor :: proc(db: ^Db, inputs: Run_Report_Inputs, report: Run_Report, destination: string) -> (ok: bool) {
	exact := one_integer(db, `SELECT
		(SELECT count(*) FROM work_attempts WHERE task_id=?1) = CASE WHEN ?9='' THEN 1 ELSE 2 END
		AND (?9='' OR EXISTS (SELECT 1 FROM work_attempts WHERE task_id=?1 AND session_id=?9 AND generation=2))
		AND EXISTS (SELECT 1 FROM work_attempts a WHERE a.task_id=?1 AND a.session_id=?2 AND a.attempt_id=?3
			AND a.generation=1 AND json_extract(a.payload_json,'$.generation') IS 1
			AND json_extract(a.payload_json,'$.state') IS a.state
			AND json_extract(a.payload_json,'$.launch.phase') IS a.launch_phase
			AND json_extract(a.payload_json,'$.supersededByFence') IS a.superseded_by_fence
			AND json_extract(a.payload_json,'$.id') IS a.attempt_id
			AND json_extract(a.payload_json,'$.taskId') IS a.task_id
			AND json_extract(a.payload_json,'$.sessionId') IS a.session_id
			AND json_extract(a.payload_json,'$.entry') IS json_object('kind','start')
			AND json_extract(a.payload_json,'$.launch.tokenDigest') IS json_extract(?5,'$.launchDigest'))
		AND json_extract(?5,'$.route') IS 'local'
		AND NOT EXISTS (SELECT 1 FROM workflow_runtime_executions WHERE session_id=?2 AND root_session_id IS NOT ?2)
		AND (SELECT count(*) FROM work_evidence WHERE session_id=?2
			AND json_extract(payload_json,'$.kind') IS 'workflow') = 1
		AND json_extract(?5,'$.visitLimit') IS ?6 AND json_extract(?5,'$.depthLimit') IS ?7
		AND (SELECT count(*) FROM work_evidence WHERE session_id=?2
			AND json_extract(payload_json,'$.kind') IS 'sessionOutcome') = 1
		AND (SELECT count(*) FROM workflow_session_claims WHERE session_id=?2) = 1
		AND (SELECT count(*) FROM work_handovers WHERE task_id=?1) = 1
		AND EXISTS (SELECT 1 FROM work_handovers WHERE id=?4 AND task_id=?1 AND session_id=?2 AND payload_json=?8)
		AND (SELECT count(*) FROM work_evidence WHERE task_id=?1
			AND json_extract(payload_json,'$.kind') IN ('successorSpend','successorNonceSpend'))
			= CASE WHEN ?9='' THEN 0 ELSE 2 END
		AND NOT EXISTS (SELECT 1 FROM work_cancellations WHERE session_id=?2 AND (pending<>0 OR pending_handover<>0))`,
		{inputs.task, inputs.source, inputs.attempt, report.handover, inputs.binding,
		 i64(tc.MAX_STEP_VISITS), i64(tc.MAX_WORKFLOW_DEPTH), report.packet, destination}) or_return
	return exact == 1
}

@(private = "file")
successor_path :: proc(db: ^Db, inputs: Run_Report_Inputs, snapshot: Run_Suspension) -> (prefix, suffix: int, ok: bool) {
	flow := tc.workflow_parse(inputs.name, inputs.definition, inputs.payloads, db.allocator) or_return
	steps := tc.json_parse(snapshot.remaining, db.allocator) or_return
	prior := tc.json_parse(snapshot.prior, db.allocator) or_return
	if prior.kind != .Array || steps.kind != .Array || len(steps.items) == 0 ||
	   len(prior.items) >= tc.MAX_STEP_VISITS - 1 ||
	   len(steps.items) > tc.MAX_STEP_VISITS - 1 - len(prior.items) {return}
	// Report verification established path order and the checked prefix. A
	// successor additionally disallows every suffix node except local Compose.
	for step in steps.items {
		if step.kind != .String {return}
		index := tc.step_index(flow, step.text)
		if index == tc.NO_STEP || flow.steps[index].node.kind != .Compose {return}
	}
	return len(prior.items) + 1, len(steps.items), true
}

@(private = "file")
Successor_Answer :: struct {
	reservation, reservation_payload, decision_payload, evidence_payload: string,
}

@(private = "file")
read_successor_answer :: proc(db: ^Db, inputs: Run_Report_Inputs, report: Run_Report, packet: tc.Json, question: string, scheduled_version: i64, consumed: bool) -> (out: Successor_Answer, ok: bool) {
	stmt := prepare(db, `SELECT r.id,r.payload_json,d.payload_json,e.payload_json
		FROM work_pending_reservations r
		JOIN work_decisions d ON d.id=json_extract(r.payload_json,'$.decisionId') AND d.task_id=r.task_id
		JOIN work_evidence e ON e.task_id=r.task_id AND e.session_id=d.session_id
		WHERE r.task_id=?1 AND r.consumed=?8 AND d.session_id=?2
		AND (SELECT count(*) FROM work_pending_reservations WHERE task_id=?1 AND consumed=0)=1-?8
		AND json_extract(r.payload_json,'$.kind') IS 'takeover'
		AND json_extract(r.payload_json,'$.fromSessionId') IS ?2
		AND json_extract(r.payload_json,'$.fromAttemptId') IS ?3
		AND json_extract(r.payload_json,'$.handoverId') IS ?4
		AND json_extract(r.payload_json,'$.handoverDigest') IS ?5
		AND json_extract(r.payload_json,'$.scheduledVersion') IS ?6
		AND json_extract(d.payload_json,'$.id') IS d.id AND json_extract(d.payload_json,'$.task_id') IS ?1
		AND json_extract(d.payload_json,'$.producer') IS 'human'
		AND json_extract(d.payload_json,'$.kind.kind') IS 'answer'
		AND json_extract(d.payload_json,'$.kind.handover_id') IS ?4
		AND json_extract(d.payload_json,'$.kind.question_id') IS ?7
		AND (SELECT count(*) FROM work_decisions WHERE task_id=?1 AND session_id=?2
			AND json_extract(payload_json,'$.kind.kind') IS 'answer'
			AND json_extract(payload_json,'$.kind.handover_id') IS ?4
			AND json_extract(payload_json,'$.kind.question_id') IS ?7)=1
		AND json_extract(e.payload_json,'$.kind') IS 'handoverAnswer'
		AND json_extract(e.payload_json,'$.decisionId') IS d.id
		AND json_extract(e.payload_json,'$.handoverId') IS ?4
		AND json_extract(e.payload_json,'$.questionId') IS ?7
		AND (SELECT count(*) FROM work_evidence WHERE task_id=?1 AND session_id=?2
			AND json_extract(payload_json,'$.kind') IS 'handoverAnswer')=1`,
		{inputs.task, inputs.source, inputs.attempt, report.handover, report.digest, scheduled_version, question, i64(consumed)}) or_return
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != STEP_ROW {return}
	reservation := column_string(db, stmt, 0) or_return
	r := column_string(db, stmt, 1) or_return
	d := column_string(db, stmt, 2) or_return
	e := column_string(db, stmt, 3) or_return
	if reservation == "" || len(r) > LOCAL_REPORT_LIMIT || len(d) > LOCAL_REPORT_LIMIT ||
	   len(e) > LOCAL_REPORT_LIMIT || sqlite3_step(stmt) != STEP_DONE {return}
	tc.json_parse(r, db.allocator) or_return
	decision := tc.json_parse(d, db.allocator) or_return
	evidence := tc.json_parse(e, db.allocator) or_return
	kind := tc.json_get(decision, "kind") or_return
	answer := tc.json_get(kind, "answer") or_return
	witness := tc.json_get(evidence, "answer") or_return
	answer_bytes := tc.json_text(answer, true, db.allocator)
	if answer_bytes == "" || answer_bytes != tc.json_text(witness, true, db.allocator) {return}
	matches, schema, listed := questions_named(packet, question, db.allocator)
	if !listed || matches != 1 || tc.schema_validate(schema, answer, db.allocator) != .Accepted {return}
	return {reservation, r, d, e}, true
}

// The host checks that its compiled plan matches the signed proposal before
// asking for approval. Admission independently repeats the check under lock.
run_successor_validate_plan :: proc(database: string, request: Run_Request, expected: Run_Successor_Source,
                                    allocator := context.allocator) -> string {
	db := Db{allocator = allocator}
	defer db_close(&db)
	absent, failure := read_open(&db, database)
	if failure != "" {return failure}
	if absent || request.clock == nil {return SUCCESSOR_SOURCE_UNVERIFIED}
	if refused := validate_run_inputs(&db, expected.task_payload, request, request.clock(), false); refused != "" {
		return refused
	}
	manifest, pinned := pin_manifest(&db, request.workflows)
	return "" if pinned && manifest == expected.manifest else SUCCESSOR_SOURCE_UNVERIFIED
}
