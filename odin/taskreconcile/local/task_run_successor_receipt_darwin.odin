#+build darwin
package reconcilestore

import tc "../../taskcommand"

@(private)
save_successor_receipt :: proc(db: ^Db, owner: Run_Owner, version, fence: i64, outcome: string) -> bool {
	p := owner.successor
	return run(db, `UPDATE work_evidence SET payload_json=json_set(payload_json,'$.receipt',json_object(
		'taskId',?2,'attemptId',?3,'sessionId',?1,'sourceSessionId',?4,'handoverId',?5,
		'status','completed','taskState','succeeded','version',?6,'fence',?7,'outcome',json(?8)))
		WHERE session_id=?1 AND task_id=?2 AND json_extract(payload_json,'$.kind') IS 'workflow'
		AND json_extract(payload_json,'$.registration') IS 'settled' AND json_type(payload_json,'$.receipt') IS NULL`,
		{owner.session, owner.task, owner.attempt, p.source.session, p.source.handover, version, fence, outcome}, 1)
}

// A fresh store owner can observe a verified receipt. It does not obtain a
// lease, a delivery ticket or a result sink. Uncertain states return empty.
run_observe_successor :: proc(database, task, source, handover: string, allocator := context.allocator) -> (receipt: Run_Receipt, verified: bool) {
	w := Writer{db = {allocator = allocator}}
	result, valid := observe_successor_receipt(&w, database, task, source, handover)
	if !writer_end_checked(&w) || !valid {return}
	return result, true
}

@(private = "file")
observe_successor_receipt :: proc(w: ^Writer, database, task, source, handover: string) -> (receipt: Run_Receipt, verified: bool) {
	if writer_begin(w, database) != "" {return}
	db := &w.db
	destination := one_text(db, `SELECT json_extract(payload_json,'$.destination') FROM work_evidence
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.kind') IS 'successorSpend'
		AND json_extract(payload_json,'$.handoverId') IS ?3`, {task, source, handover}) or_return
	s := read_successor_source(db, w.located, task, source, handover, destination, true) or_return
	session := load_session(db, destination) or_return
	if session.status != "completed" || session.root != destination ||
	   len(session.payloads) != s.suffix_visits {return}
	ordered := tc.json_parse(s.remaining, db.allocator) or_return
	if ordered.kind != .Array || len(ordered.items) != len(session.payloads) {return}
	for payload, i in session.payloads {
		row := tc.json_parse(payload, db.allocator) or_return
		step := tc.json_string(row, "stepId") or_return
		id := tc.json_string(row, "executionId") or_return
		status := tc.json_string(row, "status") or_return
		backend := tc.json_string(row, "backend") or_return
		exact := one_text(db, "SELECT ?1 || ':' || ?2", {destination, step}) or_return
		if ordered.items[i].text != step || id != exact || status != "completed" || backend != "local" {return}
	}
	outcome := outcome_of(db, session.payloads, "completed", "null") or_return
	spend := successor_spend_key(db, "successor-source-", {s.host_pin, s.task, s.session, s.handover}) or_return
	attempt := one_text(db, `SELECT a.attempt_id FROM work_attempts a
		JOIN work_evidence e ON e.session_id=a.session_id AND e.task_id=a.task_id
		JOIN work_evidence x ON x.id=?6 AND x.task_id=a.task_id AND x.session_id=?3
		JOIN work_evidence n ON n.id=json_extract(x.payload_json,'$.nonceSpend') AND n.task_id=a.task_id AND n.session_id=?3
		JOIN work_leases l ON l.session_id=a.session_id
		JOIN workflow_session_claims c ON c.session_id=a.session_id
		WHERE a.task_id=?1 AND a.session_id=?2 AND a.generation=2
		AND a.state='reconciled' AND a.launch_phase='settled' AND a.superseded_by_fence=?8
		AND json_extract(a.payload_json,'$.outcome') IS json(?5)
		AND e.payload_json -> '$.receipt' IS json_object('taskId',?1,'attemptId',a.attempt_id,'sessionId',?2,
			'sourceSessionId',?3,'handoverId',?4,'status','completed','taskState','succeeded',
			'version',?7,'fence',?8,'outcome',json(?5))
		AND json_extract(e.payload_json,'$.kind') IS 'workflow'
		AND json_extract(e.payload_json,'$.registration') IS 'settled'
		AND json_extract(e.payload_json,'$.custody') IS json_extract(a.payload_json,'$.custody')
		AND json_extract(a.payload_json,'$.entry.kind') IS 'localSuccessor'
		AND json_extract(a.payload_json,'$.entry.spend') IS x.id AND json_extract(a.payload_json,'$.entry.nonceSpend') IS n.id
		AND json_extract(x.payload_json,'$.destination') IS a.session_id
		AND json_extract(x.payload_json,'$.attemptId') IS a.attempt_id
		AND json_extract(x.payload_json,'$.handoverId') IS ?4 AND json_extract(x.payload_json,'$.handoverDigest') IS ?9
		AND json_extract(x.payload_json,'$.reservationId') IS ?10
		AND json_extract(x.payload_json,'$.proposal') IS json_extract(a.payload_json,'$.entry.proposal')
		AND json_extract(x.payload_json,'$.grant') IS json_extract(a.payload_json,'$.launch.tokenDigest')
		AND n.payload_json IS json_set(x.payload_json,'$.kind','successorNonceSpend')
		AND l.state='released' AND l.fence=?8-1 AND l.credential_digest IS NULL
		AND c.phase='released' AND c.owner=a.attempt_id AND c.execution_id IS NULL
		AND c.generation IS json_extract(a.payload_json,'$.custody.claimGeneration')
		AND (SELECT count(*) FROM workflow_session_claims WHERE session_id=?2)=1
		AND (SELECT count(*) FROM work_evidence WHERE session_id=?2
			AND json_extract(payload_json,'$.kind') IS 'sessionOutcome'
			AND json_extract(payload_json,'$.attemptId') IS a.attempt_id
			AND json_extract(payload_json,'$.sessionStatus') IS 'completed')=1`,
		{task, destination, source, handover, outcome, spend, s.version+2, s.fence+2, s.handover_digest, s.reservation}) or_return
	if attempt == "" || !same_file(database, w.located, db.allocator) {return}
	return {status = .Completed, task_state = "succeeded", task = task, attempt = attempt, session = destination}, true
}
