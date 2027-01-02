#+build darwin
package reconcilestore

import "core:crypto"
import "core:crypto/sha2"
import "core:mem"
import "core:sys/posix"
import tc "../../taskcommand"
import tr ".."

// The proposal contains only nonsecret data. All string fields borrow the
// reserved job arena through admission, delivery, execution and settlement.
Run_Successor_Proposal :: struct {
	source: Run_Successor_Source,
	destination, attempt, claim, issuer, instance, nonce: string,
	pid, ttl_nanos, heartbeat_nanos: i64,
	ticket: u64,
	slot: int,
	issued, expires: tr.Instant,
	lease_digest: [32]u8,
}

Run_Successor_Gate :: struct {
	data: rawptr,
	// Atomically claims the host-installed approval and wipes its raw token.
	// A true result holds the admission gate until classification.
	enter: proc(rawptr, [32]u8, [32]u8) -> bool,
	live: proc(rawptr) -> bool,
}

@(private)
successor_hash_field :: proc(hash: ^sha2.Context_256, field: string) {
	size := u64be(len(field))
	sha2.update(hash, (cast(^[8]u8)&size)[:])
	sha2.update(hash, transmute([]u8)field)
}

@(private)
successor_hash_number :: proc(hash: ^sha2.Context_256, number: u64) {
	bytes := u64be(number)
	sha2.update(hash, (cast(^[8]u8)&bytes)[:])
}

run_successor_commitment :: proc(proposal: ^Run_Successor_Proposal) -> (digest: [32]u8) {
	hash: sha2.Context_256
	sha2.init_256(&hash)
	s := &proposal.source
	fields := []string{
		"noko.work.successor.v1", s.task, s.attempt, s.session, s.handover, s.handover_digest,
		s.task_payload, s.host_pin, s.intent_pin, s.manifest, s.report_body, s.report_signature, s.snapshot,
		s.reservation, s.reservation_payload, s.decision_payload, s.evidence_payload, s.workflow,
		s.variables, s.resume, s.remaining, proposal.destination, proposal.attempt,
		proposal.claim, proposal.issuer, proposal.instance, proposal.nonce, "composed", "local",
	}
	for field in fields {successor_hash_field(&hash, field)}
	numbers := []u64{
		u64(s.version), u64(s.fence), u64(s.prefix_visits), u64(s.suffix_visits),
		u64(proposal.pid), u64(proposal.ttl_nanos), u64(proposal.heartbeat_nanos),
		proposal.ticket, u64(proposal.slot), u64(proposal.issued.seconds), u64(proposal.issued.nanos),
		u64(proposal.expires.seconds), u64(proposal.expires.nanos),
		u64(tc.MAX_STEP_VISITS), u64(tc.MAX_WORKFLOW_DEPTH), 2,
	}
	for number in numbers {successor_hash_number(&hash, number)}
	sha2.update(&hash, proposal.lease_digest[:])
	sha2.final(&hash, digest[:])
	return
}

run_successor_lease_digest :: proc(credential: []u8) -> (digest: [32]u8) {
	hash: sha2.Context_256
	defer mem.zero_explicit(&hash, size_of(hash))
	sha2.init_256(&hash)
	sha2.update(&hash, credential)
	sha2.final(&hash, digest[:])
	return
}

@(private)
SUCCESSOR_GRANT_UNVERIFIED :: "task successor grant could not be verified"

@(private)
successor_deadline :: proc(p: ^Run_Successor_Proposal, now: tr.Instant) -> bool {
	bound := min(p.ttl_nanos, 30_000_000_000)
	return run_valid_deadline(p.issued, bound) && !tr.before(now, p.issued) &&
		tr.before(now, p.expires) && !tr.before(later(p.issued, bound), p.expires)
}

run_admit_successor :: proc(database: string, request: Run_Request, proposal: ^Run_Successor_Proposal,
                            grant: [32]u8, gate: Run_Successor_Gate, allocator := context.allocator) -> (Run_Owner, string, tc.Admission_Disposition) {
	w := Writer{db = {allocator = allocator}}
	owner, message, commit_attempted := admit_successor_transaction(&w, database, request, proposal, grant, gate)
	clean := writer_end_checked(&w)
	if !clean || (commit_attempted && message != "") {
		return {}, "task successor transfer could not be confirmed", .Unknown
	}
	if message != "" {return {}, message, .Rolled_Back}
	return owner, "", .Committed
}

@(private = "file")
admit_successor_transaction :: proc(w: ^Writer, database: string, request: Run_Request, p: ^Run_Successor_Proposal,
                                     grant: [32]u8, gate: Run_Successor_Gate) -> (Run_Owner, string, bool) {
	if p == nil || request.clock == nil || gate.enter == nil || gate.live == nil || request.mode != .Composed ||
	   request.ticket == 0 || request.ticket != p.ticket || request.slot < 0 || request.slot >= tc.RUN_CAPACITY ||
	   request.slot != p.slot || request.task != p.source.task || request.workflow != p.source.workflow ||
	   request.expected_version != p.source.version || request.ttl_nanos != p.ttl_nanos ||
	   request.heartbeat_nanos != p.heartbeat_nanos || p.pid != i64(posix.getpid()) || p.issuer == "" ||
	   p.instance == "" || p.nonce == "" || request.session == "" || request.session == p.source.session ||
	   request.attempt == "" || request.attempt == p.source.attempt || request.claim == "" ||
	   request.session != p.destination || request.attempt != p.attempt || request.claim != p.claim ||
	   len(request.credential) != 32 || request.launch_token != "" {return {}, SUCCESSOR_GRANT_UNVERIFIED, false}
	raw_grant := grant
	if crypto.is_zero_constant_time(raw_grant[:]) == 1 {return {}, SUCCESSOR_GRANT_UNVERIFIED, false}
	lease := transmute([]u8)request.credential
	if crypto.is_zero_constant_time(lease) == 1 {return {}, SUCCESSOR_GRANT_UNVERIFIED, false}
	if failure := writer_begin(w, database); failure != "" {return {}, failure, false}
	now := request.clock()
	if !successor_deadline(p, now) {return {}, SUCCESSOR_GRANT_UNVERIFIED, false}
	db := &w.db
	s, verified := read_successor_source(db, w.located, p.source.task, p.source.session, p.source.handover)
	if !verified || s != p.source || !work_store_matches(request.store, w.located) ||
	   (request.store != {} && request.expected_fence != s.fence) {return {}, SUCCESSOR_SOURCE_UNVERIFIED, false}
	if failure := validate_run_inputs(db, s.task_payload, request, now, false); failure != "" {return {}, failure, false}
	manifest, pinned := pin_manifest(db, request.workflows)
	if !pinned || manifest != s.manifest {return {}, SUCCESSOR_SOURCE_UNVERIFIED, false}
	policy, checked := successor_policy(db, s.task_payload, s.task)
	if !checked {return {}, db_message(db), false}

	variant := p^
	variant.source = s
	commitment := run_successor_commitment(&variant)
	lease_digest := run_successor_lease_digest(lease)
	if lease_digest != p.lease_digest {return {}, SUCCESSOR_GRANT_UNVERIFIED, false}
	nonce, nonce_allocated := successor_spend_key(db, "successor-nonce-", {p.nonce})
	spend, spend_allocated := successor_spend_key(db, "successor-source-", {s.host_pin, s.task, s.session, s.handover})
	if !nonce_allocated || !spend_allocated {return {}, db_message(db), false}
	unspent, queried := one_integer(db, "SELECT count(*)=0 FROM work_evidence WHERE id IN (?1,?2)", {spend, nonce})
	if !tc.successor_may_reissue(unspent != 1, !queried) {return {}, SUCCESSOR_SOURCE_UNVERIFIED, false}
	task_run_durability_boundary("work-successor-transfer-before-gate")
	if !successor_deadline(p, request.clock()) || !gate.enter(gate.data, commitment, grant) {
		return {}, SUCCESSOR_GRANT_UNVERIFIED, false
	}

	policy.scheduled, policy.consistent, policy.predecessor_verified = true, true, true
	policy.answer_verified, policy.host_matches, policy.source_unspent, policy.nonce_unspent, policy.grant_verified = true, true, true, true, true
	policy.version, policy.expected_version, policy.fence, policy.expected_fence = s.version, p.source.version, s.fence, p.source.fence
	policy.prefix_visits, policy.suffix_visits = s.prefix_visits, s.suffix_visits
	advance := tc.decide_successor(policy)
	if advance.refusal != .None {return {}, SUCCESSOR_SOURCE_UNVERIFIED, false}

	owner := Run_Owner{
		task = request.task, attempt = request.attempt, session = request.session, fence = advance.fence,
		digest = successor_hex(db, lease_digest[:]), credential = request.credential,
		launch_digest = successor_hex(db, raw_grant[:]), ticket = p.ticket, slot = p.slot, clock = request.clock,
		generation = 2, ttl_nanos = request.ttl_nanos, heartbeat_nanos = request.heartbeat_nanos, successor = p,
	}
	frozen := successor_hex(db, commitment[:])
	if len(owner.digest) != 64 || len(owner.launch_digest) != 64 || len(frozen) != 64 {return {}, db_message(db), false}
	if !write_successor_transfer(w, request, owner, advance, now, spend, nonce, frozen) {return {}, db_message(db), false}
	task_run_durability_boundary("work-successor-transfer-before")
	if !gate.live(gate.data) {return {}, SUCCESSOR_GRANT_UNVERIFIED, false}
	current := request.clock()
	if tr.before(current, now) || !successor_deadline(p, current) ||
	   !tr.before(current, later(now, request.ttl_nanos)) {
		return {}, SUCCESSOR_GRANT_UNVERIFIED, false
	}
	if failure := writer_commit(w); failure != "" {return {}, failure, true}
	task_run_durability_boundary("work-successor-transfer-after")
	return owner, "", true
}

@(private)
successor_hex :: proc(db: ^Db, bytes: []u8) -> string {
	out, err := make([]u8, 2 * len(bytes), db.allocator)
	if err != nil {return ""}
	encode_run_hex(bytes, out)
	return string(out)
}

@(private)
successor_spend_key :: proc(db: ^Db, domain: string, fields: []string) -> (key: string, ok: bool) {
	h: sha2.Context_256
	out: [32]u8
	sha2.init_256(&h)
	successor_hash_field(&h, domain)
	for s in fields {successor_hash_field(&h, s)}
	sha2.final(&h, out[:])
	digest := successor_hex(db, out[:])
	if len(digest) != 64 {return}
	return one_text(db, "SELECT ?1 || ?2", {domain, digest})
}

@(private)
successor_policy :: proc(db: ^Db, payload, task: string) -> (facts: tc.Successor_Facts, ok: bool) {
	stmt := prepare(db, `SELECT
		EXISTS(SELECT 1 FROM work_attempts a LEFT JOIN work_leases l ON l.session_id=a.session_id
			LEFT JOIN workflow_session_claims c ON c.session_id=a.session_id
			WHERE a.task_id=?2 AND (a.state IN ('prepared','running') OR l.state='active' OR c.phase='active')),
		EXISTS(SELECT 1 FROM work_cancellations c JOIN work_attempts a ON a.session_id=c.session_id
			WHERE a.task_id=?2 AND (c.pending<>0 OR c.pending_handover<>0)),
		NOT EXISTS(SELECT 1 FROM json_each(?1,'$.dependsOn') d WHERE NOT EXISTS
			(SELECT 1 FROM work_tasks t WHERE t.id=d.value AND t.state='succeeded')),
		json_extract(?1,'$.placement') IS NULL OR json_extract(?1,'$.placement.kind') IS 'local',
		COALESCE(json_type(?1,'$.guard'),'null') IN ('object','null')
		AND NOT EXISTS(SELECT 1 FROM json_each(?1,'$.guard') WHERE key NOT IN ('lease','onViolation') AND value IS NOT NULL)
		AND (json_extract(?1,'$.guard.onViolation') IS NULL OR json_extract(?1,'$.guard.onViolation') IS 'fail')`,
		{payload, task}) or_return
	defer _ = sqlite3_finalize(stmt)
	if sqlite3_step(stmt) != STEP_ROW {return}
	busy := column_integer(stmt, 0) or_return
	cancel := column_integer(stmt, 1) or_return
	dependencies := column_integer(stmt, 2) or_return
	placement := column_integer(stmt, 3) or_return
	guard := column_integer(stmt, 4) or_return
	if sqlite3_step(stmt) != STEP_DONE {return}
	return {busy = busy != 0, cancel_pending = cancel != 0, dependencies_met = dependencies == 1,
		local_placement = placement == 1, guard_supported = guard == 1}, true
}

@(private = "file")
write_successor_transfer :: proc(w: ^Writer, request: Run_Request, owner: Run_Owner, advance: tc.Successor_Advance,
                                  now: tr.Instant, spend, nonce, commitment: string) -> (ok: bool) {
	db := &w.db
	p := owner.successor
	s := &p.source
	entry := one_text(db, `SELECT json_object('kind','localSuccessor','stepId',?1,'fromAttemptId',?2,
		'fromSessionId',?3,'handoverId',?4,'reservationId',?5,'spend',?6,'nonceSpend',?7,'proposal',?8)`,
		{s.resume, s.attempt, s.session, s.handover, s.reservation, spend, nonce, commitment}) or_return
	evidence := one_text(db, `SELECT json_object('kind','successorSpend','source',?1,'destination',?2,
		'attemptId',?3,'handoverId',?4,'handoverDigest',?5,'reservationId',?6,'proposal',?7,'grant',?8,'nonceSpend',?9,'spend',?10)`,
		{s.session, owner.session, owner.attempt, s.handover, s.handover_digest, s.reservation, commitment, owner.launch_digest, nonce, spend}) or_return
	stamp := stamp_of(db, now)
	expires := stamp_of(db, later(now, owner.ttl_nanos))
	if stamp == "" || expires == "" {return false}
	return run(db, `UPDATE work_pending_reservations SET consumed=1
		WHERE id=?1 AND task_id=?2 AND consumed=0 AND payload_json=?3`, {s.reservation, s.task, s.reservation_payload}, 1) &&
		run(db, `INSERT INTO work_evidence(id,task_id,session_id,payload_json)
			SELECT ?1,task_id,session_id,?2 FROM work_handovers WHERE id=?3 AND task_id=?4 AND session_id=?5
			AND status='sealed' AND digest=?6 AND NOT EXISTS (SELECT 1 FROM work_evidence WHERE id IN (?1,?7))`,
			{spend, evidence, s.handover, s.task, s.session, s.handover_digest, nonce}, 1) &&
		run(db, `INSERT INTO work_evidence(id,task_id,session_id,payload_json)
			VALUES(?1,?2,?3,json_set(?4,'$.kind','successorNonceSpend'))`, {nonce, s.task, s.session, evidence}, 1) &&
		insert_run_attempt(db, request, owner, entry, stamp, expires) &&
		run(db, `UPDATE workflow_runtime_snapshots SET header_json=json_set(header_json,'$.currentStepId',?2)
			WHERE session_id=?1`, {owner.session, s.resume}, 1) &&
		run(db, `UPDATE work_tasks SET state='running',version=?4,fence=?5,
			payload_json=json_set(payload_json,'$.state','running','$.version',?4,'$.fence',?5)
			WHERE id=?1 AND state='scheduled' AND version=?2 AND fence=?3 AND payload_json=?6`,
			{s.task, s.version, s.fence, advance.version, advance.fence, s.task_payload}, 1) &&
		register_run(db, w.located, request, owner, s.task_payload, entry, advance.version, 2, p.pid)
}

@(private)
successor_completion_allowed :: proc(db: ^Db, row: Task_Row, task: string) -> (allowed: bool, ok: bool) {
	observed := row
	completed := Attempt_Row{payload = `{"outcome":{"sessionStatus":"completed"}}`}
	clear := plain_accept_clear(db, task, &observed, &completed) or_return
	automatic := one_integer(db, `SELECT COALESCE(json_type(?1,'$.completion'),'null') IN ('object','null')
		AND COALESCE(json_type(?1,'$.completion.requiresHumanAccept'),'null') IN ('false','null')
		AND COALESCE(json_type(?1,'$.completion.gates'),'null') IN ('array','null')
		AND COALESCE(json_type(?1,'$.completion.verification'),'null') IN ('array','null')
		AND COALESCE(json_type(?1,'$.completion.acceptance'),'null') IN ('array','null')`, {row.payload}) or_return
	return clear && automatic == 1, true
}
