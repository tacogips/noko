#+build darwin
package reconcilestore

// The storage of `noko task run ID`
// (docs/migration/noko-task-command-parity.md). Every call is one transaction, so
// no lock is held while a step runs. Every write after admission is guarded by
// the live lease. Results are owned by the caller allocator, which must be an
// arena. A nonempty message is a failure and nothing was written.

import "core:strings"
import "core:sys/posix"
import tr ".."
import tc "../../taskcommand"

SESSION_UNVERIFIED :: "session missing or failed verification"

// The lease of one admitted attempt. digest is what the lease row stores.
Run_Owner :: struct {
	task, attempt, session, digest: string,
	fence:                          i64,
	launch_digest: string,
	credential, launch_token: string, // borrowed from the trusted job until join
	ticket: u64,
	slot: int,
	clock: proc() -> tr.Instant,
	generation, ttl_nanos, heartbeat_nanos: i64,
	policy: tc.Run_Policy,
	prior_usage: tc.Policy_Usage,
	created: tr.Instant,
	successor: ^Run_Successor_Proposal, // borrowed from the reserved job
}

// credential and launch_token are raw secrets. Only their digests are stored.
Run_Request :: struct {
	task, workflow, session, attempt, decision, claim, credential, launch_token: string,
	expected_version:                                                            i64,
	ttl_nanos, heartbeat_nanos:                                                  i64,
	prepared_task: tc.Json,
	workflows: map[string]Run_Workflow_Pin,
	ticket: u64,
	slot: int,
	mode: tc.Run_Host_Mode,
	clock: proc() -> tr.Instant,
	report_key: [32]u8,
	store: Work_Store_Identity, // optional pin from a native observation
	expected_fence: i64,
}

// One update of a session. An empty payload records no execution. handover is
// the JSON record kept in the session header.
Run_Record :: struct {
	session, payload, failure, handover, nested_key: string,
	status:                                          tc.Session_Status,
}

Run_Receipt :: struct {
	status:                        tc.Session_Status,
	failure, task_state, handover: string,
	task, attempt, session: string,
}

@(private)
stamp_of :: proc(db: ^Db, at: tr.Instant) -> string {
	buf: [tr.TIMESTAMP_BYTES]u8
	stamp, allocation := strings.clone(tr.format_rfc3339(at, .Millis, &buf), db.allocator)
	return stamp if allocation == nil else ""
}

@(private)
later :: proc(now: tr.Instant, nanos: i64) -> tr.Instant {
	return tr.from_unix_nanos(now.seconds * 1_000_000_000 + i64(now.nanos) + nanos)
}

@(private = "file")
insert_session :: proc(db: ^Db, session, root, parent, workflow, stamp: string) -> bool {
	witness := witness_of(db, nil)
	if stamp == "" || len(witness) != 64 {return false}
	return run(db, "INSERT INTO workflow_runtime_snapshots(session_id,root_session_id,parent_session_id,header_json) VALUES(?1,?2,NULLIF(?3,''),json_object('sessionId',?1,'rootSessionId',?2,'parentSessionId',NULLIF(?3,''),'workflowId',?4,'status','created','failureKind',NULL,'createdAt',?5,'updatedAt',?5,'_rielaExecutionCount',0,'_rielaExecutionWitness',?6))",
		{session, root, parent, workflow, stamp, witness}, 1)
}

// The latest decision must be an applied human full rerun of this attempt whose
// named evidence all exists.
@(private)
rerun_authorized :: proc(db: ^Db, task: string, prior: Attempt_Row, version: i64) -> (authorized, ok: bool) {
	n := one_integer(db, "SELECT count(*) FROM (SELECT id,session_id,payload_json FROM work_decisions WHERE task_id=?1 ORDER BY rowid DESC LIMIT 1) d JOIN work_decision_applications p ON p.decision_id=d.id WHERE json_extract(d.payload_json,'$.producer') IS 'human' AND json_extract(d.payload_json,'$.kind.kind') IS 'rerun' AND json_extract(d.payload_json,'$.kind.from_step_id') IS NULL AND json_extract(d.payload_json,'$.kind.fromStepId') IS NULL AND json_extract(d.payload_json,'$.attempt_id') IS ?2 AND d.session_id IS ?3 AND json_extract(p.payload_json,'$.toVersion') IS ?4 AND NOT EXISTS (SELECT 1 FROM json_each(d.payload_json,'$.caused_by') c WHERE NOT EXISTS (SELECT 1 FROM work_evidence e WHERE e.id=c.value AND e.task_id=?1 AND e.session_id=?3))",
		{task, prior.id, prior.session, version}) or_return
	return n == 1, true
}

// enter is invoked immediately before COMMIT. A successful call transfers
// ownership of the admission gate to the caller until commit is classified.
Run_Commit_Gate :: struct {
	data: rawptr,
	enter: proc(rawptr) -> bool,
}

run_admit :: proc(database: string, request: Run_Request, now: tr.Instant, allocator := context.allocator) -> (Run_Owner, string) {
	owner, message, _ := run_admit_registered(database, request, now, {}, allocator)
	return owner, message
}

run_admit_registered :: proc(database: string, request: Run_Request, now: tr.Instant, gate: Run_Commit_Gate, allocator := context.allocator) -> (Run_Owner, string, tc.Admission_Disposition) {
	w := Writer{db = {allocator = allocator}}
	if failure := writer_begin(&w, database); failure != "" {
		if !writer_end_checked(&w) {return {}, "task admission cleanup failed", .Unknown}
		return {}, failure, .Rolled_Back
	}
	current := run_clock(request.clock, now)
	owner, message := admit_in_tx(&w, request, current, gate)
	if !writer_end_checked(&w) {
		if owner.ticket != 0 && confirm_admission(database, owner, allocator) {return owner, "", .Committed}
		return {}, "task admission cleanup failed", .Unknown
	}
	if message != "" {return {}, message, .Rolled_Back}
	return owner, "", .Committed
}

@(private)
run_clock :: proc(clock: proc() -> tr.Instant, fallback: tr.Instant) -> tr.Instant {
	return clock() if clock != nil else fallback
}

@(private)
run_admission_facts :: proc(db: ^Db, task: string, row: Task_Row, prior: Attempt_Row, attempted: bool,
                            expected: i64, prepared: bool, assessment: ^tc.Policy_Assessment = nil) -> (tc.Advance, string) {
	busy, a := one_integer(db, "SELECT (SELECT count(*) FROM work_attempts WHERE task_id=?1 AND state IN ('prepared','running')) + (SELECT count(*) FROM work_leases l JOIN work_attempts a ON a.session_id=l.session_id WHERE a.task_id=?1 AND l.state='active')", {task})
	reserved, b := one_integer(db, "SELECT count(*) FROM work_pending_reservations WHERE task_id=?1 AND consumed=0", {task})
	cancelling, c := one_integer(db, "SELECT count(*) FROM work_cancellations x JOIN work_attempts a ON a.session_id=x.session_id WHERE a.task_id=?1 AND (x.pending<>0 OR x.pending_handover<>0)", {task})
	unmet, d := one_integer(db, "SELECT count(*) FROM json_each(?1,'$.dependsOn') d WHERE NOT EXISTS (SELECT 1 FROM work_tasks t WHERE t.id=d.value AND t.state='succeeded')", {row.payload})
	placed, e := one_integer(db, "SELECT json_extract(?1,'$.placement') IS NULL OR json_extract(?1,'$.placement.kind') IS 'local'", {row.payload})
	if !a || !b || !c || !d || !e {return {}, db_message(db)}
	others: i64
	authorized: bool
	if attempted {
		counted, allowed: bool
		others, counted = one_integer(db, "SELECT count(*) FROM work_attempts WHERE task_id=?1 AND generation>=?2 AND attempt_id<>?3", {task, prior.generation, prior.id})
		authorized, allowed = rerun_authorized(db, task, prior, row.version)
		if !counted || !allowed {return {}, db_message(db)}
	}
	task_json, _ := tc.json_parse(row.payload, db.allocator)
	facts := tc.Admit_Facts{
		preflighted = prepared,
		runnable_state = row.state == "ready" || row.state == "scheduled",
		scheduled = row.state == "scheduled",
		consistent = row.consistent,
		version = row.version,
		expected = expected,
		fence = row.fence,
		busy = busy != 0,
		reserved = reserved != 0,
		cancel_pending = cancelling != 0,
		dependencies_met = unmet == 0,
		local_placement = placed == 1,
		guard_supported = true,
		prior_attempt = attempted,
		prior_latest = others == 0,
		prior_generation = prior.generation,
		prior_reconciled = prior.state == "reconciled",
		prior_superseded = prior.superseded_by_fence,
		rerun_authorized = authorized,
	}
	input, read := task_policy_facts(db, task, task_json, "", {}, .Candidate)
	if !read {return {}, db_message(db)}
	result := tc.assess_run(input, .Candidate, db.allocator)
	if assessment != nil {assessment^ = result}
	return tc.admit_with_policy(facts, result), ""
}

@(private = "file")
admit_in_tx :: proc(w: ^Writer, request: Run_Request, now: tr.Instant, gate: Run_Commit_Gate) -> (owner: Run_Owner, message: string) {
	db := &w.db

	row, found, read := task_row(db, request.task)
	if !read {return {}, db_message(db)}
	if !found {return {}, tc.run_refusal_message(.Not_Runnable)}
	prior, attempted, attempt_read := latest_attempt(db, request.task)
	if !attempt_read {return {}, db_message(db)}

	if !work_store_matches(request.store, w.located) ||
	   (request.store != {} && request.expected_fence != row.fence) {return {}, tc.run_refusal_message(.Not_Runnable)}
	assessment: tc.Policy_Assessment
	advance, unread := run_admission_facts(db, request.task, row, prior, attempted, request.expected_version,
		request.prepared_task.kind == .Object && len(request.workflows) != 0, &assessment)
	if unread != "" {return {}, unread}
	if advance.refusal != .None {return {}, tc.run_refusal_message(advance.refusal)}

	if !run_credentials_valid(request) || !run_report_key_valid(request.report_key) {return {}, "invalid task launch credentials"}
	if request.ticket == 0 || request.slot < 0 || request.slot >= tc.RUN_CAPACITY || request.mode == .Unknown ||
	   request.session == "" || request.attempt == "" || request.decision == "" || request.claim == "" ||
	   (attempted && request.mode == .Composed) {return {}, tc.run_refusal_message(.Not_Runnable)}
	pin_refusal := validate_run_inputs(db, row.payload, request, now, !attempted)
	if pin_refusal != "" {return {}, pin_refusal}

	generation := prior.generation + 1 if attempted else 1
	owner = {task = request.task, attempt = request.attempt, session = request.session,
		digest = digest_hex(db, request.credential), fence = advance.fence,
		launch_digest = digest_hex(db, request.launch_token), credential = request.credential, launch_token = request.launch_token,
		ticket = request.ticket, slot = request.slot, clock = request.clock, generation = generation,
		ttl_nanos = request.ttl_nanos, heartbeat_nanos = request.heartbeat_nanos,
		policy = assessment.policy, prior_usage = assessment.prior, created = now}
	stamp := stamp_of(db, now)
	expires := stamp_of(db, later(now, request.ttl_nanos))
	if stamp == "" || expires == "" || len(owner.digest) != 64 || len(owner.launch_digest) != 64 {return {}, "cannot allocate task admission"}
	entry := `{"kind":"rerunFromStep","stepId":null}` if attempted else `{"kind":"start"}`
	written := insert_run_attempt(db, request, owner, entry, stamp, expires) &&
		run(db, "UPDATE work_tasks SET state='running',version=?3,fence=?4,payload_json=json_set(payload_json,'$.state','running','$.version',?3,'$.fence',?4) WHERE id=?1 AND version=?2",
			{request.task, row.version, advance.version, advance.fence}, 1)
	// Only the initial start is a runner decision. A rerun was decided by a person.
	if written && !attempted {
		written = run(db, "INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('id',?1,'task_id',?2,'attempt_id',?4,'producer','runner','kind',json_object('kind','start'),'created_at',?5))",
			{request.decision, request.task, request.session, request.attempt, stamp}, 1)
	}
	if !written || !register_run(db, w.located, request, owner, row.payload, entry, advance.version, generation, i64(posix.getpid())) {
		return {}, db_message(db)
	}
	if !pin_run_policy_progress(db, owner, request.decision if !attempted else "") {
		return {}, db_message(db)
	}
	if gate.enter != nil && !gate.enter(gate.data) {return {}, "task run host is closed"}
	if !tr.before(run_clock(request.clock, now), later(now, request.ttl_nanos)) {
		return {}, tc.run_refusal_message(.Lease_Lost)
	}
	if unconfirmed := writer_commit(w); unconfirmed != "" {return owner, unconfirmed}
	return owner, ""
}


@(private)
insert_run_attempt :: proc(db: ^Db, request: Run_Request, owner: Run_Owner, entry, stamp, expires: string) -> bool {
	placement, placement_error := strings.concatenate({"evidence-", request.session, "-placement"}, db.allocator)
	resolved, resolved_error := strings.concatenate({"evidence-", request.session, "-workflow"}, db.allocator)
	if placement_error != nil || resolved_error != nil {return false}
	return insert_session(db, request.session, request.session, "", request.workflow, stamp) &&
		run(db, "INSERT INTO work_attempts(session_id,attempt_id,task_id,state,generation,launch_phase,superseded_by_fence,payload_json) VALUES(?1,?2,?3,'running',?4,'started',NULL,json_object('id',?2,'taskId',?3,'sessionId',?1,'generation',?4,'state','running','workflowName',?5,'entry',json(?7),'launch',json_object('phase','started','tokenDigest',?8,'reservedAt',?6,'updatedAt',?6),'supersededByFence',NULL,'outcome',NULL))",
			{request.session, request.attempt, request.task, owner.generation, request.workflow, stamp, entry, owner.launch_digest}, 1) &&
		run(db, "INSERT INTO work_leases(session_id,fence,state,credential_digest,expires_at) VALUES(?1,?2,'active',?3,?4)",
			{request.session, owner.fence, owner.digest, expires}, 1) &&
		run(db, "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('attemptId',?4,'kind','placement','placement','local'))",
			{placement, request.task, request.session, request.attempt}, 1) &&
		run(db, "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('attemptId',?4,'kind','workflow','workflowName',?5))",
			{resolved, request.task, request.session, request.attempt, request.workflow}, 1) &&
		run(db, "INSERT INTO workflow_session_claims(session_id,generation,owner,phase,execution_id) VALUES(?1,?2,?3,'active',NULL)",
			{request.session, request.claim, request.attempt}, 1)
}

@(private)
lease_facts :: proc(db: ^Db, owner: Run_Owner, now: tr.Instant) -> (facts: tc.Lease_Facts, ok: bool) {
	stmt := prepare(db, "SELECT l.state='active', l.fence=?2 AND t.fence=?2, l.credential_digest IS ?3, COALESCE(julianday(l.expires_at)>julianday(?4),0), EXISTS(SELECT 1 FROM work_cancellations c WHERE c.session_id=?1 AND (c.pending<>0 OR c.pending_handover<>0)) FROM work_leases l JOIN work_tasks t ON t.id=?5 WHERE l.session_id=?1",
		{owner.session, owner.fence, owner.digest, stamp_of(db, now), owner.task}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == STEP_DONE {return {}, true}
	if rc != STEP_ROW {
		db_note(db)
		return
	}
	active := column_integer(stmt, 0) or_return
	fenced := column_integer(stmt, 1) or_return
	digest := column_integer(stmt, 2) or_return
	unexpired := column_integer(stmt, 3) or_return
	cancelled := column_integer(stmt, 4) or_return
	return {active = active == 1, fence_matches = fenced == 1, digest_matches = digest == 1, unexpired = unexpired == 1, cancel_pending = cancelled != 0}, true
}

@(private)
guarded_begin :: proc(w: ^Writer, database: string, owner: Run_Owner, now: tr.Instant) -> string {
	if failure := writer_begin(w, database); failure != "" {return failure}
	if !match_run_registration(&w.db, w.located, owner, "delivered") {return tc.run_refusal_message(.Lease_Lost)}
	facts, ok := lease_facts(&w.db, owner, run_clock(owner.clock, now))
	if !ok {return db_message(&w.db)}
	return tc.run_refusal_message(tc.lease_stop(facts))
}

run_renew :: proc(database: string, owner: Run_Owner, ttl_nanos: i64, fallback_now: tr.Instant, allocator := context.allocator, queued := false) -> string {
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := writer_begin(&w, database); failure != "" {return failure}
	now := run_clock(owner.clock, fallback_now)
	if ttl_nanos != owner.ttl_nanos || !run_valid_deadline(now, ttl_nanos) {return "invalid task lease policy"}
	if !match_run_registration(&w.db, w.located, owner, "queued" if queued else "delivered") {
		return tc.run_refusal_message(.Lease_Lost)
	}
	if owner.successor != nil {
		now = owner.clock()
		if !run_valid_deadline(now, ttl_nanos) {return "invalid task lease policy"}
	}
	facts, ok := lease_facts(&w.db, owner, now)
	if !ok {return db_message(&w.db)}
	if stop := tc.lease_stop(facts); stop != .None {return tc.run_refusal_message(stop)}
	if !run(&w.db, "UPDATE work_leases SET expires_at=?3 WHERE session_id=?1 AND fence=?2 AND state='active'", {owner.session, owner.fence, stamp_of(&w.db, later(now, ttl_nanos))}, 1) {
		return db_message(&w.db)
	}
	return writer_commit(&w)
}

run_child :: proc(database: string, owner: Run_Owner, child, parent, workflow: string, now: tr.Instant, allocator := context.allocator) -> string {
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := guarded_begin(&w, database, owner, now); failure != "" {return failure}
	if !run_guard_unlatched(&w.db, owner) {return POLICY_EVIDENCE_UNVERIFIED}
	if !insert_session(&w.db, child, owner.session, parent, workflow, stamp_of(&w.db, now)) {return db_message(&w.db)}
	return writer_commit(&w)
}

// Appends the execution, then updates the header count and witness with it.
run_record :: proc(database: string, owner: Run_Owner, record: Run_Record, now: tr.Instant, allocator := context.allocator) -> string {
	failure, _ := run_record_checked(database, owner, record, now, allocator)
	return failure
}

// Surrender after a refused record needs positive rollback evidence. A
// confirmed refusal leaves the accepted prefix available to the stopped owner.
run_record_checked :: proc(database: string, owner: Run_Owner, record: Run_Record, now: tr.Instant, allocator := context.allocator) -> (failure: string, rolled_back: bool) {
	w := Writer{db = {allocator = allocator}}
	result := write_record(&w, database, owner, record, now)
	if !writer_end_checked(&w) {return "task execution record could not be confirmed", false}
	return result, result != ""
}

@(private = "file")
write_record :: proc(w: ^Writer, database: string, owner: Run_Owner, record: Run_Record, now: tr.Instant) -> string {
	if failure := guarded_begin(w, database, owner, now); failure != "" {return failure}
	if record.session == owner.session && (record.status == .Completed || record.status == .Failed) {
		return "root result requires settlement"
	}
	if failure := record_in_tx(&w.db, owner, record, run_clock(owner.clock, now)); failure != "" {return failure}
	if owner.successor != nil {
		facts, checked := lease_facts(&w.db, owner, owner.clock())
		if !checked {return db_message(&w.db)}
		if stop := tc.lease_stop(facts); stop != .None {return tc.run_refusal_message(stop)}
	}
	return writer_commit(w)
}

@(private)
record_in_tx :: proc(db: ^Db, owner: Run_Owner, record: Run_Record, now: tr.Instant, finalizing := false) -> string {
	if !run_guard_unlatched(db, owner) {return POLICY_EVIDENCE_UNVERIFIED}
	session, loaded := load_session(db, record.session)
	if !loaded || session.root != owner.session {
		return db.failed if db.failed != "" else SESSION_UNVERIFIED
	}
	if record.session == owner.session {
		if session.status == "completed" || session.status == "failed" || session.status == "cancelled" || session.status == "suspended" ||
		   (finalizing && session.status != "running") {
			return tc.run_refusal_message(.Not_Terminal)
		}
		if finalizing {
			root, ok := one_integer(db, "SELECT root_session_id=?1 AND parent_session_id IS NULL AND json_extract(header_json,'$.parentSessionId') IS NULL FROM workflow_runtime_snapshots WHERE session_id=?1", {owner.session})
			if !ok {return db_message(db)}
			if root != 1 {return SESSION_UNVERIFIED}
		}
	}
	cursor := ""
	if owner.successor != nil {
		valid: bool
		cursor, valid = successor_record_cursor(db, owner, record, len(session.payloads), finalizing)
		if !valid {return REGISTRATION_UNVERIFIED}
	}
	payloads := session.payloads
	payload := record.payload
	if payload != "" && owner.policy.max_tokens.enabled {
		measured, valid := one_text(db, "SELECT json_set(?1,'$.tokens',0) WHERE json_type(?1) IS 'object'", {payload})
		if !valid {return db_message(db)}
		payload = measured
	}
	if payload != "" {
		ordinal := len(payloads)
		if ordinal == max(int) {return "session execution count overflow"}
		grown, allocation := make([]string, ordinal + 1, db.allocator)
		if allocation != nil {return "cannot allocate session executions"}
		copy(grown, payloads)
		grown[ordinal] = payload
		payloads = grown

		digest := digest_hex(db, payload)
		if len(digest) != 64 {return "cannot allocate session execution digest"}
		if !run(db, "INSERT OR IGNORE INTO workflow_runtime_payloads(root_session_id,sha256,payload) VALUES(?1,?2,CAST(?3 AS BLOB))", {owner.session, digest, payload}) ||
		   !run(db, "INSERT INTO workflow_runtime_executions(session_id,ordinal,root_session_id,payload_sha256) VALUES(?1,?2,?3,?4)", {record.session, i64(ordinal), owner.session, digest}, 1) {
			return db_message(db)
		}
		if record.nested_key != "" {
			nested, ok := has_table(db, "workflow_nested_invocation_refs")
			if !ok {return db_message(db)}
			if nested && !run(db, "INSERT INTO workflow_nested_invocation_refs(invocation_key,root_session_id,payload_sha256,role) VALUES(?1,?2,?3,'caller')", {record.nested_key, owner.session, digest}, 1) {
				return db_message(db)
			}
		}
	}
	witness := witness_of(db, payloads)
	stamp := stamp_of(db, now)
	if len(witness) != 64 || stamp == "" {return "cannot allocate session execution witness"}

	if !run(db, "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.status',?2,'$.failureKind',NULLIF(?3,''),'$.updatedAt',?4,'$._rielaExecutionCount',?5,'$._rielaExecutionWitness',?6) WHERE session_id=?1",
		{record.session, tc.SESSION_STATUS_NAMES[record.status], record.failure, stamp, i64(len(payloads)), witness}, 1) {
		return db_message(db)
	}
	if owner.successor != nil && !run(db, `UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.currentStepId',NULLIF(?2,''))
		WHERE session_id=?1`, {record.session, cursor}, 1) {return db_message(db)}
	if record.handover != "" && !run(db, "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.handover',json(?2)) WHERE session_id=?1", {record.session, record.handover}, 1) {
		return db_message(db)
	}
	if payload != "" && owner.policy.active && !advance_run_policy_progress(db, owner, now) {return db_message(db)}
	return ""
}

// The verified committed state of one session.
run_session_state :: proc(database, session: string, allocator := context.allocator) -> (status: tc.Session_Status, failure, message: string) {
	db := Db{allocator = allocator}
	defer db_close(&db)
	absent, failed := read_open(&db, database)
	if absent {return .Created, "", "work store not found"}
	if failed != "" {return .Created, "", failed}
	return session_state(&db, session)
}

@(private = "file")
session_state :: proc(db: ^Db, id: string) -> (status: tc.Session_Status, failure, message: string) {
	session, loaded := load_session(db, id)
	if !loaded {return .Created, "", db.failed if db.failed != "" else SESSION_UNVERIFIED}
	known: bool
	status, known = tc.session_status_of(session.status)
	if !known {return .Created, "", SESSION_UNVERIFIED}
	kind, read := one_text(db, "SELECT COALESCE(json_extract(header_json,'$.failureKind'),'') FROM workflow_runtime_snapshots WHERE session_id=?1", {id})
	if !read {return .Created, "", db_message(db)}
	return status, kind, ""
}

// What a close or settlement observed about the owner inside its transaction.
@(private = "file")
Owned :: struct {
	row:     Task_Row,
	running: bool, // task and the owner's attempt are running
	lease:   tc.Lease_Facts,
}

@(private)
observe_owner :: proc(db: ^Db, owner: Run_Owner, now: tr.Instant) -> (out: Owned, ok: bool) {
	row, found := task_row(db, owner.task) or_return
	attempt, attempted := latest_attempt(db, owner.task) or_return
	out.lease = lease_facts(db, owner, now) or_return
	out.row = row
	out.running = found && attempted && row.consistent && row.state == "running" && attempt.state == "running" &&
		attempt.id == owner.attempt && attempt.session == owner.session
	return out, true
}

// Settles the pending cancellation of the owned attempt in one transaction.
run_cancel :: proc(database: string, owner: Run_Owner, now: tr.Instant, allocator := context.allocator) -> string {
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := writer_begin(&w, database); failure != "" {return failure}
	db := &w.db
	if !match_any_run_registration(db, w.located, owner, {"queued", "delivered", "stopped", "publishing", "pending_report"}) {
		return tc.run_refusal_message(.Lease_Lost)
	}

	seen, ok := observe_owner(db, owner, now)
	if !ok {return db_message(db)}
	verdict := tc.cancel_run({running = seen.running, lease = seen.lease, version = seen.row.version, fence = seen.row.fence})
	if verdict.refusal != .None {return tc.run_refusal_message(verdict.refusal)}

	session, loaded := load_session(db, owner.session)
	if !loaded {return db.failed if db.failed != "" else SESSION_UNVERIFIED}
	if (owner.successor == nil && !end_descendants(db, owner.session, now)) ||
	   !cancel_child(db, owner.session, &session, now) || !release_run_claim(db, owner) {
		return db_message(db)
	}
	outcome, projected := outcome_of(db, session.payloads, "cancelled", CANCELLED)
	if !projected {return db_message(db)}
	stamp := stamp_of(db, now)
	evidence := strings.concatenate({"evidence-", owner.session, "-outcome"}, allocator)
	written := run(db, "UPDATE work_tasks SET state=?3,version=?4,fence=?5,payload_json=json_set(payload_json,'$.state',?3,'$.version',?4,'$.fence',?5) WHERE id=?1 AND version=?2",
			{owner.task, seen.row.version, verdict.state, verdict.version, verdict.fence}, 1) &&
		run(db, "UPDATE work_attempts SET state='reconciled',launch_phase='settled',superseded_by_fence=?2,payload_json=json_set(payload_json,'$.state','reconciled','$.launch.phase','settled','$.launch.updatedAt',?3,'$.supersededByFence',?2,'$.outcome',json(?4)) WHERE session_id=?1 AND state='running'",
			{owner.session, verdict.fence, stamp, outcome}, 1) &&
		run(db, "UPDATE work_leases SET state='released',credential_digest=NULL WHERE session_id=?1 AND state='active' AND fence=?2 AND credential_digest=?3", {owner.session, owner.fence, owner.digest}, 1) &&
		run(db, "UPDATE work_cancellations SET pending=0,pending_handover=0 WHERE session_id=?1", {owner.session}, 1) &&
		run(db, "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('attemptId',?4,'kind','sessionOutcome','sessionStatus','cancelled'))",
			{evidence, owner.task, owner.session, owner.attempt}, 1)
	if !written || !set_run_registration(db, owner, "", "cancelled") {return db_message(db)}
	return writer_commit(&w)
}

// Fences a failed attempt and leaves it reconciled for a decision, only while
// this owner still holds the lease.
Run_Surrender :: enum u8 { Unconfirmed, Executor_Stopped, Withdrawn_Before_Delivery }

run_abort :: proc(database: string, owner: Run_Owner, cause: Run_Surrender, now: tr.Instant, allocator := context.allocator) -> string {
	if cause == .Unconfirmed || owner.successor != nil {return REGISTRATION_UNVERIFIED}
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := writer_begin(&w, database); failure != "" {return failure}
	db := &w.db
	phase := "queued" if cause == .Withdrawn_Before_Delivery else "delivered"
	if cause == .Executor_Stopped && match_run_registration(db, w.located, owner, "stopped") {phase = "stopped"}
	if !match_run_registration(db, w.located, owner, phase) {return tc.run_refusal_message(.Lease_Lost)}

	seen, ok := observe_owner(db, owner, now)
	if !ok {return db_message(db)}
	// Only an explicit policy takes the decision away from a person.
	human, read := one_integer(db, "SELECT json_extract(?1,'$.director.humanEscalation.escalateOnGuardViolation') IS NOT 0", {seen.row.payload})
	if !read {return db_message(db)}
	verdict := tc.abort_run({running = seen.running, lease = seen.lease, human_decides = human == 1, version = seen.row.version, fence = seen.row.fence})
	if verdict.refusal != .None {return tc.run_refusal_message(verdict.refusal)}
	// Reconciliation admits only a lease that expired strictly before now.
	if !run(db, "UPDATE work_leases SET expires_at=?2 WHERE session_id=?1 AND state='active'", {owner.session, stamp_of(db, later(now, -1_000_000_000))}, 1) {
		return db_message(db)
	}
	surrender := owner
	if failure := fence_orphan(db, w.located, owner.session, now, &surrender, phase); failure != "" {return failure}
	if !reconcile_fenced(db, owner.task, owner.session, verdict.state) {return db_message(db)}
	return writer_commit(&w)
}

// The sealed packet of a suspended attempt, readable by `task answer`.
@(private = "file")
issue_handover :: proc(db: ^Db, owner: Run_Owner, task_payload, stamp: string) -> (id: string, ok: bool) {
	id = strings.concatenate({"handover-", owner.session}, db.allocator)
	body := one_text(db, "SELECT json_object('version',1,'id',?6,'contract',json_object('guardPolicy',json(COALESCE(json_extract(?1,'$.guard'),'{}'))),'sinks',json('[]'),'digest','','taskId',?2,'fromAttemptId',?3,'fromSessionId',?4,'createdAt',?5,'reason',json(json_remove(json_extract(header_json,'$.handover'),'$.resumeStepId'))) FROM workflow_runtime_snapshots WHERE session_id=?4",
		{task_payload, owner.task, owner.attempt, owner.session, stamp, id}) or_return
	parsed := tc.json_parse(body, db.allocator) or_return
	digest := digest_hex(db, tc.json_text(parsed, true, db.allocator))
	run(db, `INSERT INTO work_handovers(id,task_id,session_id,payload_json,digest,status) VALUES(?1,?2,?3,json_set(?4,'$.digest',?5,'$.sinks',json('[{"kind":"store"}]')),?5,'sealed')`,
		{id, owner.task, owner.session, body, digest}, 1) or_return
	return id, true
}

// final_record borrows the caller's run arena for this call. A pre-record stop
// lets the caller follow the usual cancellation or lost-owner protocol.
run_settle :: proc(database: string, owner: Run_Owner, fallback_now: tr.Instant, allocator := context.allocator, final_record: ^Run_Record = nil, guard: ^Run_Guard_Observation = nil, unwind_sample: ^Run_Guard_Measurement = nil) -> (Run_Receipt, string, tc.Run_Refusal) {
	// A failed COMMIT or disappearing process must not leave a stopped marker
	// that incorrectly asserts the outcome was never attempted.
	if guard != nil && (final_record != nil || owner.successor != nil) {return {}, REGISTRATION_UNVERIFIED, .None}
	if unwind_sample != nil && guard == nil && (final_record == nil || !owner.policy.active || owner.successor != nil) {
		return {}, REGISTRATION_UNVERIFIED, .None
	}
	publishing := false
	if final_record != nil || guard != nil {
		marked, failure := begin_run_publication(database, owner, fallback_now, allocator)
		if failure != "" {return {}, failure, .None}
		publishing = marked
	}
	w := Writer{db = {allocator = allocator}}
	if failure := writer_begin(&w, database); failure != "" {
		clean := writer_end_checked(&w)
		if clean && publishing && owner.successor == nil {restore_stopped_run(database, owner, allocator)}
		return {}, failure, .None
	}
	receipt, failure, refusal := settle_transaction(&w, owner, fallback_now, final_record, guard, unwind_sample)
	clean := writer_end_checked(&w)
	if !clean {return {}, "task publication could not be confirmed", .None}
	if failure != "" && publishing && owner.successor == nil {restore_stopped_run(database, owner, allocator)}
	if failure == "" && owner.successor != nil {
		p := owner.successor
		observed, verified := run_observe_successor(database, owner.task, p.source.session, p.source.handover, allocator)
		if !verified || observed != receipt {return {}, "task successor settlement could not be confirmed", .None}
	}
	return receipt, failure, refusal
}

@(private = "file")
settle_transaction :: proc(w: ^Writer, owner: Run_Owner, fallback_now: tr.Instant, final_record: ^Run_Record, guard: ^Run_Guard_Observation, unwind_sample: ^Run_Guard_Measurement) -> (Run_Receipt, string, tc.Run_Refusal) {
	db := &w.db
	now := run_clock(owner.clock, fallback_now)
	if !match_any_run_registration(db, w.located, owner, {"delivered", "stopped", "publishing"}) {
		return {}, tc.run_refusal_message(.Lease_Lost), .Lease_Lost
	}

	if owner.successor != nil {
		if final_record == nil || !match_run_registration(db, w.located, owner, "publishing") {
			return {}, REGISTRATION_UNVERIFIED, .None
		}
		now = owner.clock()
	}
	expiry: tr.Instant
	if final_record != nil || guard != nil {
		seen, ok := observe_owner(db, owner, now)
		if !ok {return {}, db_message(db), .None}
		stop := tc.lease_stop(seen.lease) if seen.running else tc.Run_Refusal.Lease_Lost
		if stop != .None {return {}, tc.run_refusal_message(stop), stop}
		if !match_run_registration(db, w.located, owner, "publishing") {
			return {}, REGISTRATION_UNVERIFIED, .None
		}
		expires, read := one_text(db, "SELECT expires_at FROM work_leases WHERE session_id=?1", {owner.session})
		if !read {return {}, db_message(db), .None}
		valid: bool
		expiry, valid = tr.parse_rfc3339(expires)
		if !valid {return {}, REGISTRATION_UNVERIFIED, .None}
		if final_record != nil {
			if !run_guard_unlatched(db, owner) {return {}, POLICY_EVIDENCE_UNVERIFIED, .None}
			if unwind_sample != nil {
				progress, checked := read_run_guard_progress(db, owner)
				if !checked || progress.ordinal != unwind_sample.ordinal {return {}, POLICY_EVIDENCE_UNVERIFIED, .None}
			}
			record := final_record^
			valid_result := (record.status == .Completed && record.failure == "") ||
			                (record.status == .Failed && record.failure != "")
			if record.session != owner.session || !valid_result || record.handover != "" || record.nested_key != "" {
				return {}, tc.run_refusal_message(.Not_Terminal), .None
			}
			if failure := record_in_tx(db, owner, record, now, true); failure != "" {return {}, failure, .None}
		}
	}
	now = run_clock(owner.clock, now)
	if (final_record != nil || guard != nil) && !tr.before(now, expiry) {
		return {}, tc.run_refusal_message(.Lease_Lost), .Lease_Lost
	}
	candidate, failure := settle_in_tx(db, owner, now, final_record, guard, unwind_sample)
	if failure != "" {
		if failure == tc.run_refusal_message(.Lease_Lost) {return {}, failure, .Lease_Lost}
		if failure == tc.run_refusal_message(.Cancellation_Pending) {return {}, failure, .Cancellation_Pending}
		return {}, failure, .None
	}
	if owner.successor != nil {task_run_durability_boundary("work-successor-settlement-before")}
	if (final_record != nil || guard != nil) && !tr.before(run_clock(owner.clock, now), expiry) {
		return {}, tc.run_refusal_message(.Lease_Lost), .Lease_Lost
	}
	if unconfirmed := writer_commit(w); unconfirmed != "" {return {}, unconfirmed, .None}
	if owner.successor != nil {task_run_durability_boundary("work-successor-settlement-after")}
	return candidate, "", .None
}

@(private = "file")
settle_in_tx :: proc(db: ^Db, owner: Run_Owner, now: tr.Instant, final_record: ^Run_Record, guard: ^Run_Guard_Observation, unwind_sample: ^Run_Guard_Measurement) -> (Run_Receipt, string) {
	seen, ok := observe_owner(db, owner, now)
	if !ok {return {}, db_message(db)}
	stop := tc.lease_stop(seen.lease) if seen.running else tc.Run_Refusal.Lease_Lost
	if stop != .None {return {}, tc.run_refusal_message(stop)}
	row := seen.row
	status, failure, broken := session_state(db, owner.session)
	if broken != "" {return {}, broken}
	if guard != nil {
		if status != .Running {return {}, SESSION_UNVERIFIED}
	} else if final_record == nil {
		if status != .Suspended {return {}, tc.run_refusal_message(.Not_Terminal)}
	} else if status != final_record.status || failure != final_record.failure {
		return {}, SESSION_UNVERIFIED
	}
	session, loaded := load_session(db, owner.session)
	if !loaded || session.root != owner.session {return {}, db.failed if db.failed != "" else SESSION_UNVERIFIED}

	facts := tc.Settle_Facts{running = seen.running, lease = seen.lease, status = status, version = row.version, fence = row.fence}
	stamp := stamp_of(db, now)
	if stamp == "" {return {}, "cannot allocate settlement timestamp"}
	assessment: tc.Policy_Assessment
	decision: tc.Policy_Settlement
	projected := false
	progress: u64
	if guard != nil {
		policy, revalidated := revalidate_live_guard(db, owner, row, guard^, now, unwind_sample)
		if !revalidated {return {}, POLICY_EVIDENCE_UNVERIFIED}
		assessment, progress = policy, guard.progress.ordinal
		if owner.policy.max_wall_ms.enabled {
			sample, matched := guard_unwind_measurement(guard^, unwind_sample)
			if !matched {return {}, POLICY_EVIDENCE_UNVERIFIED}
			elapsed := merge_guard_clock(sample.wall_ms, elapsed_ms(now, guard.progress.created))
			if !pin_guard_wall_usage(db, owner, elapsed) {return {}, db_message(db)}
		}
		decision = tc.settle_live_guard(facts, assessment)
		if decision.settlement.refusal != .None {return {}, tc.run_refusal_message(decision.settlement.refusal)}
		if decision.failure_kind == "" {return {}, POLICY_EVIDENCE_UNVERIFIED}
		status, failure = .Failed, decision.failure_kind
		if !end_descendants(db, owner.session, now) {return {}, db_message(db)}
		projected = true
	}

	name := tc.SESSION_STATUS_NAMES[status]
	kind := "null"
	if failure != "" {
		quoted, allocation := strings.builder_make(db.allocator)
		if allocation != nil || !tc.json_write_string(&quoted, failure) {return {}, "cannot allocate settlement failure"}
		kind = strings.to_string(quoted)
	}
	outcome, built := outcome_of(db, session.payloads, name, kind)
	if !built {return {}, db_message(db)}
	if guard == nil {
		decision, assessment, projected, progress, broken = report_settlement(db, owner, row, facts, outcome, now, unwind_sample)
		if broken != "" {return {}, broken}
	} else {
		task, parsed := tc.json_parse(row.payload, db.allocator)
		value, valid := tc.json_parse(outcome, db.allocator)
		if !parsed || !valid {return {}, POLICY_EVIDENCE_UNVERIFIED}
		input, read := task_policy_facts(db, owner.task, task, owner.session, value, .Report)
		if !read || !input.current.loaded {return {}, POLICY_EVIDENCE_UNVERIFIED}
		input.current.status, input.current.failure_kind = name, failure
		projection := tc.assess_run(input, .Report, db.allocator)
		assessment.gate_history, assessment.gate_results = projection.gate_history, projection.gate_results
	}
	settlement := decision.settlement
	if settlement.refusal != .None {return {}, tc.run_refusal_message(settlement.refusal)}
	if owner.successor != nil && settlement.state != "succeeded" {return {}, REGISTRATION_UNVERIFIED}

	history := ""
	if projected {
		history = "corrupt" if assessment.gate_history == .Corrupt else "unchecked"
		if assessment.gate_history == .Sound {
			history = "sound"
			outcome, built = outcome_gate_results(db, outcome, assessment.gate_results)
			if !built {return {}, db_message(db)}
		}
		if !write_guard_assessment(db, owner, assessment, progress, stamp, decision.stop) {return {}, db_message(db)}
	}
	receipt := Run_Receipt{status = status, failure = failure, task_state = settlement.state}
	evidence, allocation := strings.concatenate({"evidence-", owner.session, "-outcome"}, db.allocator)
	if allocation != nil {return {}, "cannot allocate outcome evidence id"}
	if final_record != nil || guard != nil {
		fresh := run_clock(owner.clock, now)
		if tr.before(fresh, now) {return {}, tc.run_refusal_message(.Lease_Lost)}
		lease, checked := lease_facts(db, owner, fresh)
		if !checked {return {}, db_message(db)}
		if fresh_stop := tc.lease_stop(lease); fresh_stop != .None {return {}, tc.run_refusal_message(fresh_stop)}
	}
	written := run(db, "UPDATE work_tasks SET state=?3,version=?4,fence=?5,payload_json=json_set(payload_json,'$.state',?3,'$.version',?4,'$.fence',?5) WHERE id=?1 AND version=?2",
			{owner.task, row.version, settlement.state, settlement.version, settlement.fence}, 1) &&
		run(db, "UPDATE work_attempts SET state='reconciled',launch_phase='settled',superseded_by_fence=?2,payload_json=json_set(payload_json,'$.state','reconciled','$.launch.phase','settled','$.launch.updatedAt',?3,'$.supersededByFence',?2,'$.outcome',json(?4)) WHERE session_id=?1 AND state='running'",
			{owner.session, settlement.fence, stamp, outcome}, 1) &&
		run(db, "UPDATE work_leases SET state='released',credential_digest=NULL WHERE session_id=?1 AND state='active' AND fence=?2 AND credential_digest=?3", {owner.session, owner.fence, owner.digest}, 1) &&
		run(db, "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_patch(json_object('attemptId',?4,'kind','sessionOutcome','sessionStatus',?5), CASE WHEN ?6='' THEN '{}' ELSE json_object('policyProjection',1,'gateHistory',?6) END))",
			{evidence, owner.task, owner.session, owner.attempt, name, history}, 1) &&
		release_run_claim(db, owner)
	if !written || !set_run_registration(db, owner, "", "settled") {return {}, db_message(db)}
	if status == .Suspended {
		issued: bool
		receipt.handover, issued = issue_handover(db, owner, row.payload, stamp)
		if !issued {return {}, db_message(db)}
	} else {
		buf: [tr.TIMESTAMP_BYTES]u8
		updated := tr.format_rfc3339(now, .Auto, &buf) if owner.policy.active else stamp
		if !save_terminal(db, owner.session, name, kind, updated, witness_of(db, session.payloads)) {
			return {}, db_message(db)
		}
	}
	if projected {receipt.task, receipt.attempt, receipt.session = owner.task, owner.attempt, owner.session}
	if owner.successor != nil {
		if !save_successor_receipt(db, owner, settlement.version, settlement.fence, outcome) {return {}, db_message(db)}
		receipt.task, receipt.attempt, receipt.session = owner.task, owner.attempt, owner.session
	}
	return receipt, ""
}
