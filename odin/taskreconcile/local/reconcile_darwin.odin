#+build darwin
package reconcilestore

// The ordered scan and the one-transaction repair of expired local owners
// (docs/migration/noko-task-reconcile.md). Every result is owned by the caller
// allocator, which must be an arena. A nonempty message is a failure.

import "core:strings"
import "core:sys/posix"
import tr ".."
import st "../../runstore"
import ta "../../taskattempt"
import tc "../../taskcommand"

@(private)
UNSAFE_STORE :: "work store is unsafe or unreadable"
@(private)
LEASE_LOST :: `{"unknown":"leaseLost"}`
@(private)
CANCELLED :: `"cancelled"`
// Ancestry bound of one fanout tree. A larger store is refused.
@(private)
MAX_DESCENDANTS :: 4096

// Sessions whose active lease expired strictly before now, in byte order. A
// missing database or lease table is an empty result. Nothing is written.
scan :: proc(database: string, now: tr.Instant, allocator := context.allocator) -> (ids: []string, message: string) {
	located, status := locate(database, allocator)
	switch status {
	case .Absent:
		return nil, ""
	case .Refused:
		return nil, UNSAFE_STORE
	case .Found:
	}
	defer posix.close(posix.FD(located.directory))
	db := Db{allocator = allocator}
	defer db_close(&db)
	name, flags := database, OPEN_READONLY | OPEN_NOFOLLOW
	if !located.has_log {
		name, flags = immutable_uri(database, allocator), OPEN_READONLY | OPEN_URI
	}
	if !db_open(&db, name, flags) {return nil, db_message(&db)}
	if !same_file(database, located, allocator) {return nil, UNSAFE_STORE}
	if wrong := generation_message(&db); wrong != "" {return nil, wrong}
	present, ok := has_table(&db, "work_leases")
	if !ok {return nil, db_message(&db)}
	if !present {return nil, ""}
	buf: [tr.TIMESTAMP_BYTES]u8
	rows, read := text_rows(&db, "SELECT session_id FROM work_leases WHERE state='active' AND julianday(expires_at)<julianday(?1) ORDER BY session_id", {tr.format_rfc3339(now, .Auto, &buf)})
	if !read {return nil, db_message(&db)}
	return rows, ""
}

// Repairs exactly ids at the scan instant, or nothing.
apply :: proc(database: string, ids: []string, now: tr.Instant, allocator := context.allocator) -> (message: string) {
	if len(ids) == 0 {return ""}
	located, status := locate(database, allocator)
	if status != .Found {return UNSAFE_STORE}
	defer posix.close(posix.FD(located.directory))

	// The owner points at itself and stays here until closed.
	owner: st.Owner
	token, held := st.acquire(&owner, located.directory, located.device, located.directory_ino)
	if held.reason != .None {
		return OWNER_BUSY if held.reason == .Busy else "work store ownership refused"
	}
	defer _ = st.close(&owner, token)

	db := Db{allocator = allocator}
	defer db_close(&db)
	if !db_open(&db, database, OPEN_READWRITE | OPEN_NOFOLLOW) {return db_message(&db)}
	if !same_file(database, located, allocator) {return UNSAFE_STORE}
	if wrong := generation_message(&db); wrong != "" {return wrong}
	if !run(&db, "PRAGMA foreign_keys=ON") || !run(&db, "BEGIN IMMEDIATE") {return db_message(&db)}
	committed := false
	defer if !committed {_ = run(&db, "ROLLBACK")}

	for id in ids {
		if failure := fence_orphan(&db, located, id, now); failure != "" {return failure}
	}
	if st.owner_bound(&owner, token) != .None || !same_file(database, located, allocator) {
		return "work store ownership lost"
	}
	if !run(&db, "COMMIT") {return db_message(&db)}
	committed = true
	return ""
}

// The verified stored session: its header and ordered execution payload bytes.
@(private)
Session :: struct {
	payloads: []string,
	digests:  []string,
	root:     string,
	status:   string,
	updated:  tr.Instant,
}

@(private)
digest_hex :: proc(db: ^Db, data: string) -> string {
	digest := ta.sha256(transmute([]u8)data)
	hex := "0123456789abcdef"
	out, allocation := make([]u8, 2 * len(digest), db.allocator)
	if allocation != nil {return ""}
	for b, i in digest {
		out[2 * i] = hex[b >> 4]
		out[2 * i + 1] = hex[b & 15]
	}
	return string(out)
}

// Stored payloads are canonical JSON, so the witness covers their joined bytes.
@(private)
witness_of :: proc(db: ^Db, payloads: []string) -> string {
	builder, allocation := strings.builder_make(db.allocator)
	if allocation != nil || !tc.json_write_part(&builder, "[") {return ""}
	for payload, i in payloads {
		if i > 0 && !tc.json_write_part(&builder, ",") {return ""}
		if !tc.json_write_part(&builder, payload) {return ""}
	}
	if !tc.json_write_part(&builder, "]") {return ""}
	return digest_hex(db, strings.to_string(builder))
}

@(private)
load_session :: proc(db: ^Db, id: string, max_executions := max(int)) -> (out_result: Session, success: bool) {
	stmt := prepare(db, `SELECT json_extract(header_json,'$.sessionId'),json_extract(header_json,'$.rootSessionId'),
		json_extract(header_json,'$.status'),json_extract(header_json,'$.updatedAt'),
		json_extract(header_json,'$._rielaExecutionWitness'),json_extract(header_json,'$._rielaExecutionCount')
		FROM workflow_runtime_snapshots WHERE session_id=?1 AND root_session_id IS json_extract(header_json,'$.rootSessionId')`, {id}) or_return
	header_finalized := false
	defer if !header_finalized {_ = sqlite3_finalize(stmt)}
	if rc := sqlite3_step(stmt); rc != STEP_ROW {
		if rc != STEP_DONE {db_note(db)}
		return {}, false
	}
	stored := column_string(db, stmt, 0) or_return
	root := column_string(db, stmt, 1) or_return
	status := column_string(db, stmt, 2) or_return
	stamp := column_string(db, stmt, 3) or_return
	witness := column_string(db, stmt, 4) or_return
	count := column_integer(stmt, 5) or_return
	if rc := sqlite3_step(stmt); rc != STEP_DONE {
		if rc != STEP_ROW {db_note(db)}
		return {}, false
	}
	header_status := sqlite3_finalize(stmt)
	header_finalized = true
	if header_status != 0 {db_note(db); return {}, false}
	if len(witness) != 64 || stored != id || count < 0 || count > i64(max_executions) {return {}, false}
	switch status {
	case "created", "running", "suspended", "completed", "failed", "cancelled":
	case:
		return {}, false
	}
	updated := tr.parse_rfc3339(stamp) or_return
	actual := one_integer(db, "SELECT count(*) FROM workflow_runtime_executions WHERE session_id=?1", {id}) or_return
	if actual != count {return {}, false}

	rows := prepare(db, `SELECT e.ordinal,e.payload_sha256,CAST(p.payload AS TEXT) FROM workflow_runtime_executions e
		LEFT JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256
		WHERE e.session_id=?1 AND e.root_session_id=?2 ORDER BY e.ordinal`, {id, root}) or_return
	rows_finalized := false
	defer if !rows_finalized {_ = sqlite3_finalize(rows)}
	payloads, payload_allocation := make([]string, int(count), db.allocator)
	digests, digest_allocation := make([]string, int(count), db.allocator)
	if payload_allocation != nil || digest_allocation != nil {return {}, false}
	for i in 0 ..< int(count) {
		rc := sqlite3_step(rows)
		if rc != STEP_ROW {
			if rc != STEP_DONE {db_note(db)}
			return {}, false
		}
		ordinal := column_integer(rows, 0) or_return
		digest := column_string(db, rows, 1) or_return
		payload := column_string(db, rows, 2) or_return
		if ordinal != i64(i) || len(digest) != 64 || digest_hex(db, payload) != digest {return {}, false}
		if valid := one_integer(db, "SELECT json_valid(?1)", {payload}) or_return; valid != 1 {return {}, false}
		payloads[i], digests[i] = payload, digest
	}
	if rc := sqlite3_step(rows); rc != STEP_DONE {
		if rc != STEP_ROW {db_note(db)}
		return {}, false
	}
	rows_status := sqlite3_finalize(rows)
	rows_finalized = true
	if rows_status != 0 {db_note(db); return {}, false}
	if witness_of(db, payloads) != witness {return {}, false}
	return {root = root, status = status, updated = updated, payloads = payloads, digests = digests}, true
}

// Writes the terminal header and retires what a terminal save retires.
@(private)
save_terminal :: proc(db: ^Db, id, status, failure_json, updated, witness: string) -> bool {
	if updated == "" || len(witness) != 64 {return false}
	if owned := has_table(db, "workflow_inbound_bindings") or_return; owned {
		n := one_integer(db, "SELECT count(*) FROM workflow_inbound_bindings WHERE session_id=?1", {id}) or_return
		if n != 0 {return false}
	}
	run(db, "UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.status',?2,'$.failureKind',json(?3),'$.updatedAt',?4,'$._rielaExecutionWitness',?5) WHERE session_id=?1", {id, status, failure_json, updated, witness}, 1) or_return
	if inbound := has_table(db, "workflow_inbound_receipt_state") or_return; inbound {
		// A legacy pending row becomes no_effect only if no attempt was
		// ever recorded. A recorded attempt needs exact evidence to settle.
		proven := false
		if proofs := has_table(db, "workflow_attempt_proofs") or_return; proofs {
			n := one_integer(db, "SELECT count(*) FROM workflow_attempt_proofs WHERE session_id=?1", {id}) or_return
			proven = n == 0
		}
		if proven {
			run(db, "UPDATE workflow_inbound_receipt_state SET terminal_at=unixepoch(), outcome='no_effect' WHERE session_id=?1 AND outcome='pending' AND terminal_at IS NULL", {id}) or_return
		}
		run(db, "UPDATE workflow_inbound_receipt_state SET terminal_at=unixepoch() WHERE session_id=?1 AND outcome<>'pending' AND terminal_at IS NULL", {id}) or_return
	}
	if requests := has_table(db, "work_handover_requests") or_return; requests {
		run(db, "UPDATE work_handover_requests SET consumed=1,payload_json=json_set(payload_json,'$.cancelled',json('true')) WHERE session_id=?1 AND consumed=0", {id}) or_return
	}
	return true
}

@(private)
release_claims :: proc(db: ^Db, id: string) -> bool {
	if claims := has_table(db, "workflow_session_claims") or_return; claims {
		run(db, "UPDATE workflow_session_claims SET phase='released' WHERE session_id=?1 AND phase IN ('reserved','active')", {id}) or_return
	}
	return true
}

// Cancels the running executions of one admitted child, keeping canonical bytes.
@(private)
cancel_child :: proc(db: ^Db, id: string, session: ^Session, now: tr.Instant) -> bool {
	at := now if tr.before(session.updated, now) else session.updated
	buf: [tr.TIMESTAMP_BYTES]u8
	stamp := tr.format_rfc3339(at, .Auto, &buf)
	rewritten := false
	for &payload, ordinal in session.payloads {
		running := one_integer(db, "SELECT json_extract(?1,'$.status') IS 'running'", {payload}) or_return
		if running == 0 {continue}
		// Replacing only existing members keeps the sorted member order.
		shaped := one_integer(db, "SELECT json_type(?1,'$.failureKind') IS NOT NULL AND json_type(?1,'$.completedAt') IS NOT NULL AND json_type(?1,'$.acceptedOutput') IS NOT NULL AND json_type(?1,'$.outputDigest') IS NOT NULL", {payload}) or_return
		if shaped != 1 {return false}
		payload = one_text(db, "SELECT json_remove(json_set(?1,'$.status','cancelled','$.failureKind','cancelled','$.completedAt',?2,'$.acceptedOutput',NULL,'$.outputDigest',NULL),'$.metadata.pendingRoutePublication')", {payload, stamp}) or_return
		digest := digest_hex(db, payload)
		run(db, "INSERT OR IGNORE INTO workflow_runtime_payloads VALUES(?1,?2,CAST(?3 AS BLOB))", {session.root, digest, payload}) or_return
		run(db, "UPDATE workflow_runtime_executions SET root_session_id=?3,payload_sha256=?4 WHERE session_id=?1 AND ordinal=?2", {id, i64(ordinal), session.root, digest}, 1) or_return
		rewritten = true
	}
	save_terminal(db, id, "cancelled", CANCELLED, stamp, witness_of(db, session.payloads)) or_return
	if rewritten {
		// Sweep what the replaced payloads no longer keep reachable.
		for {
			run(db, "DELETE FROM workflow_runtime_payloads AS p WHERE p.root_session_id=?1 AND NOT EXISTS (SELECT 1 FROM workflow_runtime_executions e WHERE e.root_session_id=p.root_session_id AND e.payload_sha256=p.sha256) AND NOT EXISTS (SELECT 1 FROM workflow_nested_invocation_refs n WHERE n.root_session_id=p.root_session_id AND n.payload_sha256=p.sha256) AND NOT EXISTS (SELECT 1 FROM workflow_runtime_payload_refs r WHERE r.root_session_id=p.root_session_id AND r.child_sha256=p.sha256)", {session.root}) or_return
			if sqlite3_changes(db.handle) == 0 {break}
			run(db, "DELETE FROM workflow_runtime_payload_refs AS r WHERE r.root_session_id=?1 AND NOT EXISTS (SELECT 1 FROM workflow_runtime_payloads p WHERE p.root_session_id=r.root_session_id AND p.sha256=r.parent_sha256)", {session.root}) or_return
		}
	}
	return true
}

// Ends every session below root, found by parent and root links and by the
// pinned fanout waves. The invocation journal and unsettled attempt proofs stay
// as evidence.
@(private)
end_descendants :: proc(db: ^Db, root: string, now: tr.Instant) -> bool {
	waves := has_table(db, "workflow_local_fanout_waves") or_return
	rooted := text_rows(db, "SELECT session_id FROM workflow_runtime_snapshots WHERE root_session_id=?1 AND session_id<>?1 ORDER BY session_id", {root}) or_return
	seen, seen_error := make(map[string]bool, 16, db.allocator)
	pending, pending_error := make([dynamic]string, db.allocator)
	if seen_error != nil || pending_error != nil {return false}
	if _, err := map_insert(&seen, root, true); err != nil {return false}
	if count, err := append(&pending, root); count != 1 || err != nil {return false}
	for len(pending) > 0 {
		parent := pop(&pending)
		children, allocation := make([dynamic]string, db.allocator)
		if allocation != nil {return false}
		parented := text_rows(db, "SELECT session_id FROM workflow_runtime_snapshots WHERE parent_session_id=?1 ORDER BY session_id", {parent}) or_return
		if count, err := append(&children, ..parented); count != len(parented) || err != nil {return false}
		if parent == root {
			if _, err := append(&children, ..rooted); err != nil {return false}
		}
		if waves {
			branches := text_rows(db, "SELECT json_extract(b.value,'$.reservation.childSessionId') FROM workflow_local_fanout_waves w, json_each(w.wave_json,'$.branches') b WHERE w.parent_session_id=?1 ORDER BY w.rowid, b.key", {parent}) or_return
			if _, err := append(&children, ..branches); err != nil {return false}
		}
		for id in children {
			if id in seen {continue}
			// seen also holds the root itself.
			if len(seen) > MAX_DESCENDANTS {return false}
			if _, err := map_insert(&seen, id, true); err != nil {return false}
			admitted := one_integer(db, "SELECT count(*) FROM workflow_runtime_snapshots WHERE session_id=?1", {id}) or_return
			if admitted == 0 {continue}
			child := load_session(db, id) or_return
			switch child.status {
			case "completed", "failed", "cancelled":
			case:
				cancel_child(db, id, &child, now) or_return
			}
			release_claims(db, id) or_return
			if _, err := append(&pending, id); err != nil {return false}
		}
	}
	return true
}

// Makes a fenced terminal attempt decidable: reconciled, with its task in state.
// The fence already advanced the version and fence.
@(private)
reconcile_fenced :: proc(db: ^Db, task, session, state: string) -> bool {
	return run(db, "UPDATE work_attempts SET state='reconciled',payload_json=json_set(payload_json,'$.state','reconciled') WHERE session_id=?1 AND state='terminal' AND launch_phase='fenced'", {session}, 1) &&
		run(db, "UPDATE work_tasks SET state=?2,payload_json=json_set(payload_json,'$.state',?2) WHERE id=?1 AND state='running'", {task, state}, 1)
}

// The outcome of one ended session with its costs, one entry per execution.
@(private)
outcome_of :: proc(db: ^Db, payloads: []string, status, failure_json: string) -> (outcome: string, ok: bool) {
	costs, allocation := strings.builder_make(db.allocator)
	if allocation != nil || !tc.json_write_part(&costs, "[") {return "", false}
	for payload, i in payloads {
		cost := one_text(db, `SELECT json_patch('{}',json_object(
			'stepExecutionId',json_extract(?1,'$.executionId'),'backend',json_extract(?1,'$.backend'),
			'totalTokens',CASE WHEN json_extract(?1,'$.tokens')>=0 THEN json_extract(?1,'$.tokens') END,
			'durationMs',CASE WHEN json_extract(?1,'$.durationMs')>=0 THEN json_extract(?1,'$.durationMs') END,
			'diagnostics',json('[]')))`, {payload}) or_return
		if i > 0 && !tc.json_write_part(&costs, ",") {return "", false}
		if !tc.json_write_part(&costs, cost) {return "", false}
	}
	if !tc.json_write_part(&costs, "]") {return "", false}
	return one_text(db, "SELECT json_object('sessionStatus',?1,'failureKind',json(?2),'gateResults',json('[]'),'costs',json(?3))",
		{status, failure_json, strings.to_string(costs)})
}

// Preserve the exact assessed order and keep the rest of the candidate intact.
@(private)
outcome_gate_results :: proc(db: ^Db, outcome: string, results: []tc.Json) -> (string, bool) {
	gates := tc.json_text({kind = .Array, items = results}, false, db.allocator)
	if gates == "" {return "", false}
	return one_text(db, "SELECT json_set(?1,'$.gateResults',json(?2))", {outcome, gates})
}

@(private)
Owner_Row :: struct {
	attempt, attempt_json, task_json, expires, task_state, attempt_state, phase, task: string,
	version, lease_fence, task_fence:                                                  i64,
}

@(private)
owner_row :: proc(db: ^Db, session: string, row: ^Owner_Row) -> (found, ok: bool) {
	stmt := prepare(db, "SELECT a.attempt_id,a.payload_json,t.payload_json,t.version,l.fence,l.expires_at,t.state,t.fence,a.state,a.launch_phase,t.id FROM work_attempts a JOIN work_tasks t ON t.id=a.task_id JOIN work_leases l ON l.session_id=a.session_id WHERE a.session_id=?1 AND a.state IN ('prepared','running') AND l.state='active'", {session}) or_return
	defer _ = sqlite3_finalize(stmt)
	rc := sqlite3_step(stmt)
	if rc == STEP_DONE {return false, true}
	if rc != STEP_ROW {
		db_note(db)
		return
	}
	row.attempt = column_string(db, stmt, 0) or_return
	row.attempt_json = column_string(db, stmt, 1) or_return
	row.task_json = column_string(db, stmt, 2) or_return
	row.version = column_integer(stmt, 3) or_return
	row.lease_fence = column_integer(stmt, 4) or_return
	row.expires = column_string(db, stmt, 5) or_return
	row.task_state = column_string(db, stmt, 6) or_return
	row.task_fence = column_integer(stmt, 7) or_return
	row.attempt_state = column_string(db, stmt, 8) or_return
	row.phase = column_string(db, stmt, 9) or_return
	row.task = column_string(db, stmt, 10) or_return
	return true, true
}

// Indexed columns and payloads must describe the same task and attempt.
@(private)
consistent :: proc(db: ^Db, session: string, row: ^Owner_Row) -> (agrees, ok: bool) {
	valid := one_integer(db, "SELECT json_valid(?1) AND json_valid(?2)", {row.attempt_json, row.task_json}) or_return
	if valid != 1 {return false, true}
	n := one_integer(db, `SELECT json_extract(?2,'$.id') IS json_extract(?1,'$.taskId') AND json_extract(?2,'$.id') IS ?10 AND json_extract(?1,'$.id') IS ?3 AND json_extract(?1,'$.sessionId') IS ?4 AND json_type(?2,'$.version') IS 'integer' AND json_extract(?2,'$.version') IS ?5 AND json_type(?2,'$.fence') IS 'integer' AND json_extract(?2,'$.fence') IS ?6 AND json_extract(?1,'$.state') IS ?7 AND json_extract(?1,'$.launch.phase') IS ?8 AND json_extract(?2,'$.state') IS ?9`,
		{row.attempt_json, row.task_json, row.attempt, session, row.version, row.task_fence, row.attempt_state, row.phase, row.task_state, row.task}) or_return
	return n == 1, true
}

// Observes one owner, decides, then writes every dependent record.
@(private)
fence_orphan :: proc(db: ^Db, store: Located, id: string, now: tr.Instant, surrender: ^Run_Owner = nil, surrender_phase := "") -> string {
	row: Owner_Row
	found, read := owner_row(db, id, &row)
	if !read {return db_message(db)}
	facts := tr.Facts{found = found, now = now}
	session: Session
	if found {
		facts.expires, facts.expiry_valid = tr.parse_rfc3339(row.expires)
		agrees, checked := consistent(db, id, &row)
		if !checked {return db_message(db)}
		facts.consistent = agrees
		facts.task_fence, facts.lease_fence, facts.version = row.task_fence, row.lease_fence, row.version
		if agrees {
			launch, ok := one_integer(db, "SELECT json_type(?1,'$.launch') IS 'object'", {row.attempt_json})
			if !ok {return db_message(db)}
			facts.has_launch = launch == 1
		}
		session, facts.session_readable = load_session(db, id)
		if db.failed != "" {return db.failed}
		if facts.session_readable {
			switch session.status {
			case "completed", "failed", "cancelled": facts.session_terminal = true
			}
			facts.session_future = tr.before(now, session.updated)
		}
		linked, ok := has_table(db, "workflow_local_fanout_child_claims")
		if !ok {return db_message(db)}
		if linked {
			n, counted := one_integer(db, "SELECT count(*) FROM workflow_local_fanout_child_claims WHERE child_session_id=?1", {id})
			if !counted {return db_message(db)}
			facts.linked_child = n != 0
		}
		cancel, cancel_ok := one_integer(db, "SELECT count(*) FROM work_cancellations WHERE session_id=?1 AND pending<>0", {id})
		handover, handover_ok := one_integer(db, "SELECT count(*) FROM work_cancellations WHERE session_id=?1 AND pending_handover<>0", {id})
		if !cancel_ok || !handover_ok {return db_message(db)}
		facts.pending_cancel, facts.pending_handover = cancel != 0, handover != 0
	}
	decision := tr.decide(facts)
	if decision.refusal != .None {return tr.refusal_message(decision.refusal)}

	successor, checked := successor_custody_present(db, id)
	if !checked || successor {return REGISTRATION_UNVERIFIED}
	registration, verified := read_run_registration(db, store, id)
	if !verified {return REGISTRATION_UNVERIFIED}
	if !registration.legacy {
		allowed := false
		if surrender != nil {
			allowed = session.status != "suspended" && registration.phase == surrender_phase &&
				match_run_registration(db, store, surrender^, surrender_phase)
		} else {
			allowed = can_fence_registered_run(db, registration, row, session, now, facts.expires)
		}
		if !allowed {return REGISTRATION_UNVERIFIED}
		if !set_run_registration(db, {session = id}, registration.phase, "fenced") {return db_message(db)}
	}

	now_buf, seen_buf, expired_buf: [tr.TIMESTAMP_BYTES]u8
	stamp := tr.format_rfc3339(now, .Auto, &now_buf)
	observed := tr.format_rfc3339(now, .Millis, &seen_buf)
	expired := tr.format_rfc3339(facts.expires, .Millis, &expired_buf)
	if !save_terminal(db, id, "failed", LEASE_LOST, stamp, witness_of(db, session.payloads)) ||
	   !release_claims(db, id) || !end_descendants(db, id, now) {
		return db_message(db)
	}
	outcome, projected := outcome_of(db, session.payloads, "failed", LEASE_LOST)
	if !projected {return db_message(db)}
	evidence := strings.concatenate({"evidence-", row.attempt, "-owner-loss"}, db.allocator)
	written := run(db, "UPDATE work_tasks SET fence=?1,version=?2,payload_json=json_set(payload_json,'$.fence',?1,'$.version',?2) WHERE id=?3 AND version=?4", {decision.fence, decision.version, row.task, row.version}, 1) &&
		run(db, "UPDATE work_attempts SET state='terminal',launch_phase='fenced',superseded_by_fence=?1,payload_json=json_set(payload_json,'$.state','terminal','$.launch.phase','fenced','$.launch.updatedAt',?2,'$.supersededByFence',?1,'$.outcome',json(?3)) WHERE session_id=?4 AND state IN ('prepared','running')", {decision.fence, stamp, outcome, id}, 1) &&
		run(db, "UPDATE work_leases SET state='fenced',credential_digest=NULL WHERE session_id=?1 AND state='active' AND fence=?2", {id, row.lease_fence}, 1) &&
		run(db, "INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,json_object('attemptId',?4,'expiredAt',?5,'fence',?6,'kind','ownerLoss','observedAt',?7,'previousFence',?8))", {evidence, row.task, id, row.attempt, expired, decision.fence, observed, row.lease_fence}, 1)
	return "" if written else db_message(db)
}
