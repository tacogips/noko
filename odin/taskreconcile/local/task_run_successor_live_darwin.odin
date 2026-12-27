#+build darwin
package reconcilestore

import "core:crypto"
import "core:sys/posix"
import tc "../../taskcommand"
import tr ".."

@(private)
match_successor_registration :: proc(db: ^Db, store: Located, owner: Run_Owner, row: Run_Registration_Row) -> (ok: bool) {
	p := owner.successor
	if p == nil || owner.generation != 2 || owner.session != p.destination || owner.attempt != p.attempt ||
	   owner.task != p.source.task || row.mode != "composed" || row.manifest != p.source.manifest ||
	   p.pid != i64(posix.getpid()) || owner.fence != p.source.fence + 1 ||
	   len(owner.credential) != 32 || owner.launch_token != "" {return false}
	digest := run_successor_lease_digest(transmute([]u8)owner.credential)
	if crypto.is_zero_constant_time(digest[:]) == 1 || digest != p.lease_digest ||
	   successor_hex(db, digest[:]) != owner.digest {return false}
	s := read_successor_source(db, store, p.source.task, p.source.session, p.source.handover, owner.session) or_return
	if s != p.source {return false}

	frozen := run_successor_commitment(p)
	commitment := successor_hex(db, frozen[:])
	spend := successor_spend_key(db, "successor-source-", {s.host_pin, s.task, s.session, s.handover}) or_return
	nonce := successor_spend_key(db, "successor-nonce-", {p.nonce}) or_return
	if len(commitment) != 64 {return false}
	links := one_integer(db, `SELECT json_extract(?1,'$.entry') IS json_object('kind','localSuccessor','stepId',?2,
		'fromAttemptId',?3,'fromSessionId',?4,'handoverId',?5,'reservationId',?6,'spend',?7,'nonceSpend',?8,'proposal',?9)
		AND json_extract(?1,'$.claimGeneration') IS ?10
		AND json_extract(?1,'$.claimOwner') IS ?11 AND json_extract(?1,'$.claimExecution') IS NULL
		AND json_extract(?1,'$.version') IS ?12
		AND (SELECT count(*) FROM work_evidence WHERE session_id=?14 AND json_extract(payload_json,'$.kind') IS 'workflow')=1
		AND NOT EXISTS (SELECT 1 FROM workflow_runtime_executions WHERE session_id=?14 AND root_session_id IS NOT ?14)
		AND NOT EXISTS (SELECT 1 FROM workflow_runtime_snapshots WHERE session_id<>?14
			AND (root_session_id=?14 OR parent_session_id=?14))
		AND EXISTS (SELECT 1 FROM work_evidence e JOIN work_evidence n ON n.id=?8
			WHERE e.id=?7 AND e.task_id=?13 AND e.session_id=?4 AND n.task_id=?13 AND n.session_id=?4
			AND e.payload_json IS json_object('kind','successorSpend','source',?4,'destination',?14,
			'attemptId',?11,'handoverId',?5,'handoverDigest',?15,'reservationId',?6,'proposal',?9,'grant',?16,
			'nonceSpend',?8,'spend',?7)
			AND n.payload_json IS json_set(e.payload_json,'$.kind','successorNonceSpend'))`,
		{row.binding, s.resume, s.attempt, s.session, s.handover, s.reservation, spend, nonce, commitment,
		 p.claim, owner.attempt, s.version + 1, s.task, owner.session, s.handover_digest, owner.launch_digest}) or_return
	return links == 1
}

// Delivery is a separate transaction. A committed row without the live job
// cannot reach this path, and an uncertain delivery cannot enter the executor.
run_deliver_successor :: proc(database: string, owner: Run_Owner, allocator := context.allocator) -> string {
	if owner.successor == nil || owner.clock == nil {return REGISTRATION_UNVERIFIED}
	w := Writer{db = {allocator = allocator}}
	failure := deliver_successor_transaction(&w, database, owner)
	if !writer_end_checked(&w) {return "task successor delivery could not be confirmed"}
	return failure
}

@(private = "file")
deliver_successor_transaction :: proc(w: ^Writer, database: string, owner: Run_Owner) -> string {
	if failure := writer_begin(w, database); failure != "" {return failure}
	db := &w.db
	if !match_run_registration(db, w.located, owner, "queued") {return REGISTRATION_UNVERIFIED}
	now := owner.clock()
	facts, read := lease_facts(db, owner, now)
	if !read {return db_message(db)}
	if stop := tc.lease_stop(facts); stop != .None {return tc.run_refusal_message(stop)}
	if !run_valid_deadline(now, owner.ttl_nanos) {return "invalid task lease policy"}
	task_run_durability_boundary("work-successor-delivery-before")
	facts, read = lease_facts(db, owner, owner.clock())
	if !read {return db_message(db)}
	if stop := tc.lease_stop(facts); stop != .None {return tc.run_refusal_message(stop)}
	if !set_run_registration(db, owner, "queued", "delivered") ||
	   !run(db, "UPDATE work_leases SET expires_at=?2 WHERE session_id=?1 AND state='active' AND fence=?3 AND credential_digest=?4",
		   {owner.session, stamp_of(db, later(now, owner.ttl_nanos)), owner.fence, owner.digest}, 1) {return db_message(db)}
	if !tr.before(owner.clock(), later(now, owner.ttl_nanos)) {return tc.run_refusal_message(.Lease_Lost)}
	if failure := writer_commit(w); failure != "" {return "task successor delivery could not be confirmed"}
	task_run_durability_boundary("work-successor-delivery-after")
	return ""
}

// Check the same destination cursor and record ordinal while saving. The
// executor supplies one step payload at a time. The last payload is staged
// for settlement, so a failed final commit accepts neither payload nor receipt.
@(private)
successor_record_cursor :: proc(db: ^Db, owner: Run_Owner, record: Run_Record, ordinal: int,
                                  finalizing: bool) -> (next: string, ok: bool) {
	s := &owner.successor.source
	if record.session != owner.session || record.handover != "" || record.nested_key != "" ||
	   record.failure != "" || ordinal < 0 || ordinal >= s.suffix_visits {return}
	if record.status != (.Completed if finalizing else .Running) {return}
	if finalizing != (ordinal == s.suffix_visits - 1) && record.payload != "" {return}
	steps := tc.json_parse(s.remaining, db.allocator) or_return
	if steps.kind != .Array || len(steps.items) != s.suffix_visits {return}
	expected := steps.items[ordinal].text
	cursor := one_text(db, `SELECT json_extract(header_json,'$.currentStepId') FROM workflow_runtime_snapshots
		WHERE session_id=?1 AND json_extract(header_json,'$._rielaExecutionCount') IS ?2`, {owner.session, i64(ordinal)}) or_return
	if cursor != expected {return}
	if record.payload == "" {return expected, ordinal == 0 && !finalizing}

	payload := tc.json_parse(record.payload, db.allocator) or_return
	step := tc.json_string(payload, "stepId") or_return
	execution := tc.json_string(payload, "executionId") or_return
	status := tc.json_string(payload, "status") or_return
	backend := tc.json_string(payload, "backend") or_return
	failure := tc.json_get(payload, "failureKind") or_return
	output := tc.json_get(payload, "acceptedOutput") or_return
	hash := tc.json_string(payload, "outputDigest") or_return
	id := one_text(db, "SELECT ?1 || ':' || ?2", {owner.session, expected}) or_return
	if step != expected || execution != id || status != "completed" || backend != "local" ||
	   failure.kind != .Null || output.kind != .Object || len(hash) != 64 {return}
	output_bytes := tc.json_text(output, true, db.allocator)
	if output_bytes == "" || digest_hex(db, output_bytes) != hash {return}
	return "" if finalizing else steps.items[ordinal + 1].text, true
}

@(private)
release_run_claim :: proc(db: ^Db, owner: Run_Owner) -> bool {
	if owner.successor == nil {return release_claims(db, owner.session)}
	return run(db, `UPDATE workflow_session_claims SET phase='released'
		WHERE session_id=?1 AND generation=?2 AND owner=?3 AND phase='active' AND execution_id IS NULL`,
		{owner.session, owner.successor.claim, owner.attempt}, 1)
}

// A partial successor registration still owns custody. Keep all independent
// durable indications out of ordinary orphan and rerun recovery.
@(private)
successor_custody_present :: proc(db: ^Db, id: string) -> (present: bool, ok: bool) {
	marked := one_integer(db, `SELECT EXISTS (
		SELECT 1 FROM work_attempts WHERE session_id=?1
		AND (json_extract(payload_json,'$.entry.kind') IS 'localSuccessor'
			OR json_extract(payload_json,'$.custody.entry.kind') IS 'localSuccessor')
		UNION ALL SELECT 1 FROM work_evidence WHERE
			(session_id=?1 AND json_extract(payload_json,'$.custody.entry.kind') IS 'localSuccessor')
			OR ((id LIKE 'successor-source-%' OR id LIKE 'successor-nonce-%'
				OR json_extract(payload_json,'$.kind') IN ('successorSpend','successorNonceSpend'))
				AND json_extract(payload_json,'$.destination') IS ?1))`, {id}) or_return
	return marked == 1, true
}
