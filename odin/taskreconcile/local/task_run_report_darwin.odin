#+build darwin
package reconcilestore

import "core:crypto/ed25519"
import "core:strings"
import tc "../../taskcommand"
import tr ".."

@(private)
LOCAL_REPORT_UNVERIFIED :: "task suspended report could not be verified"
@(private)
LOCAL_REPORT_LIMIT :: 4 * 1024 * 1024

@(private)
encode_run_hex :: proc(bytes, out: []u8) {
	hex := "0123456789abcdef"
	for b, i in bytes {
		out[2*i] = hex[b >> 4]
		out[2*i+1] = hex[b & 15]
	}
}

@(private)
run_report_key_valid :: proc(bytes: [ed25519.PUBLIC_KEY_SIZE]u8) -> bool {
	value := bytes
	if value == ([ed25519.PUBLIC_KEY_SIZE]u8{}) {return false}
	key: ed25519.Public_Key
	return ed25519.public_key_set_bytes(&key, value[:])
}

@(private = "file")
decode_report_hex :: proc(text: string, out: []u8) -> bool {
	if len(text) != 2 * len(out) {return false}
	for c, i in text {
		value: u8
		switch {
		case '0' <= c && c <= '9': value = u8(c - '0')
		case 'a' <= c && c <= 'f': value = u8(10 + c - 'a')
		case: return false
		}
		if i % 2 == 0 {out[i/2] = value << 4} else {out[i/2] |= value}
	}
	return true
}

@(private)
Run_Report_Inputs :: struct {
	task, attempt, source, intent, name: string,
	binding, phase, pending, signature: string,
	definition, payloads, manifest: string,
	task_payload: string,
	version, fence: i64,
}

// The immutable admission record is the trust anchor on both the pending and
// reported paths. There is no conversion of these digests into a Run_Owner.
@(private)
report_inputs :: proc(db: ^Db, store: Located, source: string) -> (out: Run_Report_Inputs, ok: bool) {
	stmt := prepare(db, `SELECT t.id,a.attempt_id,t.intent_id,json_extract(a.payload_json,'$.workflowName'),
		json_extract(a.payload_json,'$.custody'),json_extract(e.payload_json,'$.registration'),
		COALESCE(json_extract(e.payload_json,'$.report.body'),''),COALESCE(json_extract(e.payload_json,'$.report.signature'),''),
		json_extract(e.payload_json,'$.rootDefinition'),json_extract(e.payload_json,'$.rootPayloads'),
		json_extract(e.payload_json,'$.tree'),t.payload_json,t.version,t.fence
		FROM work_attempts a JOIN work_tasks t ON t.id=a.task_id
		JOIN work_evidence e ON e.session_id=a.session_id AND e.task_id=t.id
		WHERE a.session_id=?1 AND a.generation=1
		AND json_extract(a.payload_json,'$.custody.format') IS 1 AND json_extract(a.payload_json,'$.custody.generation') IS 1
		AND json_extract(a.payload_json,'$.custody.device') IS printf('%016llx',?2)
		AND json_extract(a.payload_json,'$.custody.file') IS printf('%016llx',?3)
		AND json_extract(a.payload_json,'$.custody.directory') IS printf('%016llx',?4)
		AND json_extract(a.payload_json,'$.custody.session') IS a.session_id
		AND json_extract(a.payload_json,'$.custody.attempt') IS a.attempt_id
		AND json_extract(a.payload_json,'$.custody.task') IS t.id
		AND json_extract(a.payload_json,'$.custody.intent') IS t.intent_id
		AND json_extract(a.payload_json,'$.custody.entry') IS json_extract(a.payload_json,'$.entry')
		AND json_extract(a.payload_json,'$.custody') IS json_extract(e.payload_json,'$.custody')
		AND json_extract(e.payload_json,'$.attemptId') IS a.attempt_id
		AND json_extract(e.payload_json,'$.kind') IS 'workflow'`,
		{source, i64(store.device), i64(store.file_ino), i64(store.directory_ino)}) or_return
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != STEP_ROW {return}
	inputs := Run_Report_Inputs{source = source}
	inputs.task = column_string(db, stmt, 0) or_return
	inputs.attempt = column_string(db, stmt, 1) or_return
	inputs.intent = column_string(db, stmt, 2) or_return
	inputs.name = column_string(db, stmt, 3) or_return
	inputs.binding = column_string(db, stmt, 4) or_return
	inputs.phase = column_string(db, stmt, 5) or_return
	inputs.pending = column_string(db, stmt, 6) or_return
	inputs.signature = column_string(db, stmt, 7) or_return
	inputs.definition = column_string(db, stmt, 8) or_return
	inputs.payloads = column_string(db, stmt, 9) or_return
	inputs.manifest = column_string(db, stmt, 10) or_return
	inputs.task_payload = column_string(db, stmt, 11) or_return
	inputs.version = column_integer(stmt, 12) or_return
	inputs.fence = column_integer(stmt, 13) or_return
	if sqlite3_step(stmt) != STEP_DONE {return}
	return inputs, true
}

@(private)
Run_Suspension :: struct {
	header, handover, variables, prior, remaining, resume, input, stamp, witness: string,
	outcome: string,
}

@(private)
read_run_suspension :: proc(db: ^Db, r: Run_Report_Inputs) -> (out: Run_Suspension, ok: bool) {
	if len(r.definition) > LOCAL_REPORT_LIMIT || len(r.payloads) > LOCAL_REPORT_LIMIT {return}
	binding := tc.json_parse(r.binding, db.allocator) or_return
	tree := tc.json_string(binding, "treeDigest") or_return
	pinned_task := tc.json_string(binding, "taskContract") or_return
	actual_task := run_task_contract(db, r.task_payload) or_return
	if pinned_task != actual_task {return}
	if len(tree) != 64 || tree != digest_hex(db, r.manifest) {return}
	root := one_integer(db, `SELECT count(*) FROM json_each(?1) WHERE json_extract(value,'$.name') IS ?2
		AND json_extract(value,'$.definition') IS ?3 AND json_extract(value,'$.payloads') IS ?4`,
		{r.manifest, r.name, digest_hex(db, r.definition), digest_hex(db, r.payloads)}) or_return
	if root != 1 {return}
	flow := tc.workflow_parse(r.name, r.definition, r.payloads, db.allocator) or_return
	session := load_session(db, r.source) or_return
	if session.status != "suspended" || session.root != r.source || len(session.payloads) == 0 {return}
	header := one_text(db, `SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1
		AND root_session_id=?1 AND parent_session_id IS NULL AND json_extract(header_json,'$.parentSessionId') IS NULL
		AND json_extract(header_json,'$.workflowId') IS ?2`, {r.source, r.name}) or_return
	if len(header) > LOCAL_REPORT_LIMIT {return}
	snapshot := tc.json_parse(header, db.allocator) or_return
	ask := tc.json_parse(session.payloads[len(session.payloads)-1], db.allocator) or_return
	ask_step := tc.json_string(ask, "stepId") or_return
	ask_index := tc.step_index(flow, ask_step)
	kind, prefix, suffix := tc.local_continuation_path(flow, ask_index, db.allocator)
	if kind != .Supported || len(session.payloads) != len(prefix) + 1 {return}

	task := tc.json_parse(r.task_payload, db.allocator) or_return
	plan := tc.json_get(task, "plan") or_return
	source := tc.json_get(plan, "workflow") or_return
	source_name := tc.json_string(source, "name") or_return
	if source_name != r.name {return}
	input, _ := tc.json_get(source, "input")
	variables := tc.run_initial_variables(task, source, r.task, db.allocator) or_return
	prior := "[]"
	for payload, i in session.payloads {
		projected := tc.json_parse(payload, db.allocator) or_return
		step := tc.json_string(projected, "stepId") or_return
		execution := tc.json_string(projected, "executionId") or_return
		execution_id, allocated := strings.concatenate({r.source, ":", step}, db.allocator)
		if allocated != nil || execution != execution_id {return}
		backend := tc.json_string(projected, "backend") or_return
		status := tc.json_string(projected, "status") or_return
		value := tc.json_get(projected, "acceptedOutput") or_return
		failure := tc.json_get(projected, "failureKind") or_return
		hash := tc.json_string(projected, "outputDigest") or_return
		encoded := tc.json_text(value, true, db.allocator)
		if backend != "local" || failure.kind != .Null || encoded == "" || len(hash) != 64 ||
		   hash != digest_hex(db, encoded) {return}
		if i == len(prefix) {
			if status != "suspended" || value.kind != .Null || step != ask_step {return}
		} else {
			if status != "completed" || step != prefix[i] || value.kind != .Object ||
			   !tc.run_merge_variables(&variables, value) {return}
			prior = one_text(db, `SELECT json_insert(?1,'$[#]',json_object('ordinal',?2,'executionId',?3,
				'stepId',?4,'acceptedOutput',json(?5),'outputDigest',?6))`,
				{prior, i64(i), execution, step, encoded, hash}) or_return
		}
	}
	handover := tc.json_get(snapshot, "handover") or_return
	handover_text := tc.json_text(handover, true, db.allocator)
	if handover_text == "" || handover_text != tc.json_text(flow.steps[ask_index].node.payload, true, db.allocator) {return}
	remaining := "[]"
	for step in suffix {
		remaining = one_text(db, "SELECT json_insert(?1,'$[#]',?2)", {remaining, step}) or_return
	}
	stamp := tc.json_string(snapshot, "updatedAt") or_return
	witness := tc.json_string(snapshot, "_rielaExecutionWitness") or_return
	outcome := outcome_of(db, session.payloads, "suspended", "null") or_return
	encoded_variables := tc.json_text(tc.variables_object(&variables), true, db.allocator)
	encoded_input := tc.json_text(input, true, db.allocator)
	if encoded_variables == "" || encoded_input == "" {return}
	return {header, handover_text, encoded_variables, prior, remaining, suffix[0], encoded_input, stamp, witness, outcome}, true
}

@(private)
Run_Report :: struct {
	body, packet, digest, handover, snapshot, outcome, stamp: string,
	next_version, next_fence: i64,
}

@(private = "file")
build_run_report :: proc(db: ^Db, r: Run_Report_Inputs, s: Run_Suspension) -> (out: Run_Report, ok: bool) {
	exact_header := one_integer(db, `SELECT json_extract(?1,'$.currentStepId') IS ?2
		AND json_extract(?1,'$.variables') IS json(?3) AND json_extract(?1,'$.priorResults') IS json(?4)
		AND (?1 -> '$.taskInput') IS json(?5)`, {s.header, s.resume, s.variables, s.prior, s.input}) or_return
	if exact_header != 1 {return}
	binding := tc.json_parse(r.binding, db.allocator) or_return
	tree := tc.json_string(binding, "treeDigest") or_return
	version_json := tc.json_get(binding, "version") or_return
	fence_json := tc.json_get(binding, "fence") or_return
	version := tc.counter_of(version_json) or_return
	fence := tc.counter_of(fence_json) or_return
	if version >= tc.MAX_COUNTER || fence >= tc.MAX_COUNTER {return}

	id, allocation := strings.concatenate({"handover-", r.source}, db.allocator)
	if allocation != nil {return}
	unsigned := one_text(db, `SELECT json_object('version',1,'id',?1,'taskId',?2,'intentId',?3,'fromAttemptId',?4,
		'fromSessionId',?5,'generation',1,'createdAt',?6,'workflow',json_object('workflowId',?7),
		'reason',json_remove(?8,'$.resumeStepId'),'digest','','sinks',json('[]'),
		'contract',json_object('guardPolicy',json(COALESCE(json_extract(?9,'$.guard'),'{}')),
		'resumeStepId',?10,'variables',json(?11),'remainingSteps',json(?12),'continuation',
		json_object('schema',2,'source',?13,'priorResults',json(?14),'treeDigest',?15,'snapshotWitness',?16)))`,
		{id, r.task, r.intent, r.attempt, r.source, s.stamp, r.name, s.handover, r.task_payload,
		 s.resume, s.variables, s.remaining, tc.LOCAL_CONTINUATION_SOURCE, s.prior, tree, s.witness}) or_return
	if len(unsigned) > LOCAL_REPORT_LIMIT {return}
	parsed := tc.json_parse(unsigned, db.allocator) or_return
	tc.local_continuation_packet_ok(parsed) or_return
	payload := tc.json_text(parsed, true, db.allocator)
	if payload == "" {return}
	digest := digest_hex(db, payload)
	snapshot := digest_hex(db, s.header)
	if len(digest) != 64 || len(snapshot) != 64 {return}
	packet := one_text(db, `SELECT json_set(?1,'$.digest',?2,'$.sinks',json('[{"kind":"store"}]'))`, {payload, digest}) or_return
	body := one_text(db, `SELECT json_object('admission',json(?1),'timestamp',?2,'snapshot',?3,'digest',?4,
		'sinks',json_extract(?5,'$.sinks'),'packet',?5,'outcome',?6,'state','waiting','version',?7,'fence',?8)`,
		{r.binding, s.stamp, snapshot, digest, packet, s.outcome, version + 1, fence + 1}) or_return
	report := tc.json_parse(body, db.allocator) or_return
	canonical := tc.json_text(report, true, db.allocator)
	if canonical == "" || len(canonical) > LOCAL_REPORT_LIMIT {return}
	return {canonical, packet, digest, id, snapshot, s.outcome, s.stamp, version + 1, fence + 1}, true
}

@(private = "file")
run_report_signature :: proc(db: ^Db, inputs: Run_Report_Inputs, body, signature: string) -> bool {
	binding := tc.json_parse(inputs.binding, db.allocator) or_return
	key := tc.json_string(binding, "reportKey") or_return
	raw_key: [ed25519.PUBLIC_KEY_SIZE]u8
	sig: [ed25519.SIGNATURE_SIZE]u8
	if !decode_report_hex(key, raw_key[:]) || !decode_report_hex(signature, sig[:]) {return false}
	public_key: ed25519.Public_Key
	if !ed25519.public_key_set_bytes(&public_key, raw_key[:]) {return false}
	message, allocation := strings.concatenate({tc.LOCAL_REPORT_DOMAIN, body}, db.allocator)
	return allocation == nil && ed25519.verify(&public_key, transmute([]u8)message, sig[:])
}

// The ask and its signed report become durable in the same transaction.
run_suspend_signed :: proc(database: string, owner: Run_Owner, record: Run_Record, live_variables: string,
                            signing: ^ed25519.Private_Key, fallback_now: tr.Instant, allocator := context.allocator) -> string {
	if signing == nil || record.session != owner.session || record.status != .Suspended ||
	   record.payload == "" || record.handover == "" || len(live_variables) > LOCAL_REPORT_LIMIT {
		return LOCAL_REPORT_UNVERIFIED
	}
	w := Writer{db = {allocator = allocator}}
	defer writer_end(&w)
	if failure := guarded_begin(&w, database, owner, fallback_now); failure != "" {return failure}
	db := &w.db
	now := run_clock(owner.clock, fallback_now)
	if failure := record_in_tx(db, owner, record, now); failure != "" {return failure}
	inputs, loaded := report_inputs(db, w.located, owner.session)
	if !loaded || inputs.phase != "delivered" {return LOCAL_REPORT_UNVERIFIED}
	suspended, verified := read_run_suspension(db, inputs)
	if !verified || suspended.variables != live_variables {return LOCAL_REPORT_UNVERIFIED}
	if !run(db, `UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.currentStepId',?2,
		'$.variables',json(?3),'$.priorResults',json(?4),'$.taskInput',json(?5)) WHERE session_id=?1`,
		{owner.session, suspended.resume, suspended.variables, suspended.prior, suspended.input}, 1) {return db_message(db)}
	suspended.header, verified = one_text(db, "SELECT header_json FROM workflow_runtime_snapshots WHERE session_id=?1", {owner.session})
	if !verified {return db_message(db)}
	report, built := build_run_report(db, inputs, suspended)
	if !built {return LOCAL_REPORT_UNVERIFIED}

	message, allocation := strings.concatenate({tc.LOCAL_REPORT_DOMAIN, report.body}, allocator)
	if allocation != nil {return LOCAL_REPORT_UNVERIFIED}
	signature: [ed25519.SIGNATURE_SIZE]u8
	ed25519.sign(signing, transmute([]u8)message, signature[:])
	hex: [2 * ed25519.SIGNATURE_SIZE]u8
	encode_run_hex(signature[:], hex[:])
	if !run_report_signature(db, inputs, report.body, string(hex[:])) {return LOCAL_REPORT_UNVERIFIED}
	if !run(db, `UPDATE work_evidence SET payload_json=json_set(payload_json,'$.registration','pending_report',
		'$.report',json_object('body',?2,'signature',?3)) WHERE session_id=?1
		AND json_extract(payload_json,'$.kind') IS 'workflow' AND json_extract(payload_json,'$.registration') IS 'delivered'`,
		{owner.session, report.body, string(hex[:])}, 1) {return db_message(db)}
	if !run(db, "UPDATE work_attempts SET payload_json=json_set(payload_json,'$.localContinuation',2) WHERE session_id=?1",
		{owner.session}, 1) {return db_message(db)}

	task_run_durability_boundary("work-suspend-before")
	if failure := writer_commit(&w); failure != "" {return failure}
	task_run_durability_boundary("work-suspend-after")
	return ""
}

@(private = "file")
Run_Report_Receipt_State :: enum u8 { Refused, Published, Observed }

// Reopen by local store and exact predecessor session. Returning an observation
// never authorizes a second message or execution.
run_report_suspended :: proc(database, source: string, clock: proc() -> tr.Instant, allocator := context.allocator,
                            store: Work_Store_Identity = {}, gate: Run_Commit_Gate = {}, selected := Work_Panel_Row{}) ->
	(receipt: Run_Receipt, state: Run_Report_Receipt_State, failure: string) {
	if source == "" || clock == nil {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
	w := Writer{db = {allocator = allocator}}
	if failed := writer_begin(&w, database); failed != "" {
		if !writer_end_checked(&w) {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
		return {}, .Refused, failed
	}
	candidate, disposition, message := report_suspended_in_tx(&w, source, clock, store, gate, selected)
	if !writer_end_checked(&w) {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
	return candidate, disposition, message
}

@(private = "file")
report_suspended_in_tx :: proc(w: ^Writer, source: string, clock: proc() -> tr.Instant,
                                store: Work_Store_Identity, gate: Run_Commit_Gate, selected: Work_Panel_Row) -> (Run_Receipt, Run_Report_Receipt_State, string) {
	db := &w.db
	inputs, loaded := report_inputs(db, w.located, source)
	if !loaded || !work_store_matches(store, w.located) ||
	   (selected.action != .None && (selected.action != .Recover_Report || selected.task != inputs.task ||
	    selected.source != inputs.source || selected.version != inputs.version || selected.fence != inputs.fence)) {
		return {}, .Refused, LOCAL_REPORT_UNVERIFIED
	}
	report, verified := verify_run_report(db, inputs)
	if !verified {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
	if inputs.phase == "reported" {
		decision := tc.custody_report({
			disposition = .Reported, authenticated = true, exact_binding = true,
			published_matches = published_run_report(db, inputs, report, true),
			version = inputs.version, fence = inputs.fence,
		})
		if decision.action != .Observe {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
		return {}, .Observed, ""
	}
	if inputs.phase != "pending_report" {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
	registration, bound := read_run_registration(db, w.located, source)
	if !bound || registration.legacy || registration.phase != "pending_report" ||
	   registration.binding != inputs.binding {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}

	cancelling, checked_cancel := one_integer(db, "SELECT count(*) FROM work_cancellations WHERE session_id=?1 AND (pending<>0 OR pending_handover<>0)", {source})
	if !checked_cancel {return {}, .Refused, db_message(db)}
	if cancelling != 0 {return {}, .Refused, tc.run_refusal_message(.Cancellation_Pending)}

	now := clock()
	ready, checked := one_integer(db, `SELECT EXISTS(
		SELECT 1 FROM work_tasks t JOIN work_attempts a ON a.task_id=t.id JOIN work_leases l ON l.session_id=a.session_id
		WHERE t.id=?1 AND t.state='running' AND t.version=?2 AND t.fence=?3
		AND json_extract(t.payload_json,'$.version') IS t.version AND json_extract(t.payload_json,'$.fence') IS t.fence
		AND json_extract(t.payload_json,'$.state') IS t.state AND json_extract(t.payload_json,'$.id') IS t.id
		AND a.session_id=?4 AND json_extract(a.payload_json,'$.outcome') IS NULL
		AND json_extract(a.payload_json,'$.localContinuation') IS 2 AND julianday(l.expires_at)>julianday(?5)
		AND NOT EXISTS(SELECT 1 FROM work_cancellations WHERE session_id=?4 AND (pending<>0 OR pending_handover<>0))
		AND NOT EXISTS(SELECT 1 FROM work_handovers WHERE task_id=?1 AND (session_id=?4 OR json_extract(payload_json,'$.createdAt')>=?6))
		AND NOT EXISTS(SELECT 1 FROM work_evidence WHERE session_id=?4 AND json_extract(payload_json,'$.kind') IS 'sessionOutcome'))`,
		{inputs.task, report.next_version - 1, report.next_fence - 1, source, stamp_of(db, now), report.stamp})
	decision := tc.custody_report({
		disposition = .Pending, authenticated = true, exact_binding = checked && ready == 1,
		live = {active = true, fence_matches = true, digest_matches = true, unexpired = ready == 1},
		version = inputs.version, fence = inputs.fence,
	})
	if decision.action != .Publish || decision.version != report.next_version ||
	   decision.fence != report.next_fence {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
	evidence, allocated := strings.concatenate({"evidence-", source, "-outcome"}, db.allocator)
	if allocated != nil {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
	written := run(db, `UPDATE work_tasks SET state='waiting',version=?2,fence=?3,
		payload_json=json_set(payload_json,'$.state','waiting','$.version',?2,'$.fence',?3) WHERE id=?1 AND version=?4`,
		{inputs.task, report.next_version, report.next_fence, inputs.version}, 1) &&
		run(db, `UPDATE work_attempts SET state='reconciled',launch_phase='settled',superseded_by_fence=?2,
			payload_json=json_set(payload_json,'$.state','reconciled','$.launch.phase','settled','$.launch.updatedAt',?3,
			'$.supersededByFence',?2,'$.outcome',json(?4)) WHERE session_id=?1 AND state='running'`,
			{source, report.next_fence, report.stamp, report.outcome}, 1) &&
		run(db, "UPDATE work_leases SET state='released',credential_digest=NULL WHERE session_id=?1 AND state='active' AND fence=?2",
			{source, inputs.fence}, 1) &&
		run(db, `INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,
			json_object('attemptId',?4,'kind','sessionOutcome','sessionStatus','suspended'))`,
			{evidence, inputs.task, source, inputs.attempt}, 1) &&
		run(db, "INSERT INTO work_handovers(id,task_id,session_id,payload_json,digest,status) VALUES(?1,?2,?3,?4,?5,'sealed')",
			{report.handover, inputs.task, source, report.packet, report.digest}, 1) &&
		release_claims(db, source) &&
		run(db, `UPDATE work_evidence SET payload_json=json_set(payload_json,'$.registration','reported','$.report.receipt',
			json_object('taskId',?2,'attemptId',?3,'sessionId',?1,'status','suspended','taskState','waiting','handoverId',?4))
			WHERE session_id=?1 AND json_extract(payload_json,'$.registration') IS 'pending_report'
			AND json_extract(payload_json,'$.report.body') IS ?5`,
			{source, inputs.task, inputs.attempt, report.handover, report.body}, 1)
	if !written {return {}, .Refused, db_message(db)}
	task_run_durability_boundary("work-report-before")
	if gate.enter != nil && !gate.enter(gate.data) {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
	current := clock()
	live, observed := one_integer(db, "SELECT julianday(expires_at)>julianday(?2) FROM work_leases WHERE session_id=?1",
		{source, stamp_of(db, current)})
	if tr.before(current, now) || !observed || live != 1 {return {}, .Refused, LOCAL_REPORT_UNVERIFIED}
	if failure := writer_commit(w); failure != "" {return {}, .Refused, failure}
	task_run_durability_boundary("work-report-after")
	return {status = .Suspended, task_state = "waiting", handover = report.handover}, .Published, ""
}

@(private)
verify_run_report :: proc(db: ^Db, inputs: Run_Report_Inputs) -> (Run_Report, bool) {
	if inputs.pending == "" || len(inputs.pending) > LOCAL_REPORT_LIMIT ||
	   !run_report_signature(db, inputs, inputs.pending, inputs.signature) {return {}, false}
	snapshot, loaded := read_run_suspension(db, inputs)
	if !loaded {return {}, false}
	report, ok := build_run_report(db, inputs, snapshot)
	return report, ok && report.body == inputs.pending
}

@(private)
published_run_report :: proc(db: ^Db, r: Run_Report_Inputs, report: Run_Report, current_waiting: bool) -> bool {
	verified := one_integer(db, `SELECT count(*) FROM work_handovers h
		JOIN work_attempts a ON a.session_id=h.session_id JOIN work_tasks t ON t.id=h.task_id
		JOIN work_leases l ON l.session_id=a.session_id
		JOIN workflow_session_claims c ON c.session_id=a.session_id
		JOIN work_evidence e ON e.session_id=a.session_id AND e.task_id=t.id
		WHERE h.id=?1 AND h.digest=?2 AND json(h.payload_json) IS ?3 AND h.status='sealed'
		AND a.session_id=?4 AND a.attempt_id=?5 AND t.id=?6
		AND a.state='reconciled' AND a.launch_phase='settled' AND a.superseded_by_fence=?7
		AND json_extract(a.payload_json,'$.localContinuation') IS 2
		AND json_extract(a.payload_json,'$.outcome') IS json(?8)
		AND l.state='released' AND l.credential_digest IS NULL AND l.fence=?7-1
		AND c.phase='released' AND c.generation IS json_extract(?10,'$.claimGeneration')
		AND c.owner IS json_extract(?10,'$.claimOwner') AND c.execution_id IS json_extract(?10,'$.claimExecution')
		AND (?11=0 OR (t.state='waiting' AND t.version=?9 AND t.fence=?7
			AND json_extract(t.payload_json,'$.state') IS t.state AND json_extract(t.payload_json,'$.version') IS t.version
			AND json_extract(t.payload_json,'$.fence') IS t.fence))
		AND json_extract(e.payload_json,'$.registration') IS 'reported'
		AND json_extract(e.payload_json,'$.report.receipt') IS json_object('taskId',?6,'attemptId',?5,
			'sessionId',?4,'status','suspended','taskState','waiting','handoverId',?1)
		AND EXISTS(SELECT 1 FROM work_evidence o WHERE o.session_id=?4 AND o.task_id=?6
			AND json_extract(o.payload_json,'$.attemptId') IS ?5 AND json_extract(o.payload_json,'$.kind') IS 'sessionOutcome'
			AND json_extract(o.payload_json,'$.sessionStatus') IS 'suspended')`,
		{report.handover, report.digest, report.packet, r.source, r.attempt, r.task, report.next_fence,
		 report.outcome, report.next_version, r.binding, i64(current_waiting)}) or_return
	return verified == 1
}

@(private)
local_report_packet_sound :: proc(db: ^Db, store: Located, source, id, payload: string) -> bool {
	inputs := report_inputs(db, store, source) or_return
	if inputs.phase != "reported" {return false}
	report := verify_run_report(db, inputs) or_return
	return report.handover == id && report.packet == payload && published_run_report(db, inputs, report, false)
}
