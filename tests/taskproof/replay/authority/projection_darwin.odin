#+build darwin
package authority

import "core:fmt"
import tc "../../../../odin/taskcommand"

@(private)
ACTIVE_CLAIM :: `SELECT EXISTS(SELECT 1 FROM workflow_session_claims c JOIN work_attempts a USING(session_id)
	WHERE c.phase='active' AND a.generation=2 AND json_extract(a.payload_json,'$.entry.kind')='localSuccessor')`

@(private)
SOURCE_SPENT :: `SELECT EXISTS(SELECT 1 FROM work_evidence WHERE task_id='task' AND session_id='source'
	AND json_extract(payload_json,'$.kind')='successorSpend'
	AND json_extract(payload_json,'$.handoverId')='handover-source')`

@(private)
durable_json :: proc(run: ^Replay) -> (string, bool) {
	return read_sql(&run.store, fmt.tprintf(`WITH
		source AS (SELECT phase FROM workflow_session_claims WHERE session_id='source'),
		destination AS (
			SELECT d.session_id, json_extract(payload_json,'$.registration') AS registration,
				json_extract(s.header_json,'$.currentStepId') AS step,
				json_extract(s.header_json,'$._rielaExecutionCount') AS ordinal,
				json_type(payload_json,'$.receipt') IS 'object' AS receipt
			FROM work_evidence d JOIN workflow_runtime_snapshots s USING(session_id)
			WHERE json_extract(payload_json,'$.custody.entry.kind')='localSuccessor'
				AND json_extract(payload_json,'$.kind')='workflow'),
		executions AS (
			SELECT CAST(p.payload AS TEXT) AS payload FROM destination d JOIN workflow_runtime_executions e USING(session_id)
			JOIN workflow_runtime_payloads p ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256
			ORDER BY e.ordinal),
		latest AS (SELECT generation,session_id FROM work_attempts ORDER BY generation DESC LIMIT 1),
		report AS (SELECT count(*) AS n FROM work_handovers WHERE session_id='source' AND status='sealed'),
		snapshot AS (SELECT json_extract(header_json,'$.status') AS status FROM workflow_runtime_snapshots
			WHERE session_id=(SELECT session_id FROM latest))
		SELECT json_object(
			'phase',CASE WHEN '%s'='' AND state='ready' THEN 'init'
				WHEN '%s'='budget' AND state='scheduled' THEN 'budget'
				WHEN '%s'='recovery' AND state='running' AND (SELECT generation FROM latest)=1 THEN 'predecessor'
				WHEN state='waiting' AND (SELECT status FROM snapshot)='suspended' THEN 'suspended/waiting'
				ELSE state END,
			'version',version,'fence',fence,'generation',COALESCE((SELECT generation FROM latest),1),
			'release',json(CASE WHEN (SELECT phase FROM source)='released'
				AND EXISTS(SELECT 1 FROM work_leases WHERE session_id='source' AND state='released' AND credential_digest IS NULL)
				AND (SELECT n FROM report)=1 THEN 'true' ELSE 'false' END),
			'reservation',json((SELECT CASE count(*) WHEN 0 THEN 'false' WHEN 1 THEN 'true' ELSE 'null' END
				FROM work_pending_reservations WHERE task_id='task' AND consumed=0)),
			'sourceSpent',json((SELECT CASE count(*) WHEN 0 THEN 'false' WHEN 1 THEN 'true' ELSE 'null' END
				FROM work_evidence WHERE json_extract(payload_json,'$.kind')='successorSpend')),
			'nonceSpent',json((SELECT CASE count(*) WHEN 0 THEN 'false' WHEN 1 THEN 'true' ELSE 'null' END
				FROM work_evidence WHERE json_extract(payload_json,'$.kind')='successorNonceSpend')),
			'claim',json(CASE WHEN (%s) THEN 'true' ELSE 'false' END),
			'registration',COALESCE((SELECT CASE WHEN registration IN ('delivered','stopped','publishing')
				AND EXISTS(SELECT 1 FROM executions) THEN 'publishing' ELSE registration END FROM destination),''),
			'winner',(SELECT CASE count(*) WHEN 0 THEN 0 WHEN 1 THEN
				CASE max(session_id) WHEN 'destination-a' THEN 1 WHEN 'destination-b' THEN 2 ELSE -1 END
				ELSE -1 END FROM destination),
			'cursor',CASE WHEN EXISTS(SELECT 1 FROM destination) THEN
				(SELECT count(*) FROM workflow_runtime_executions WHERE session_id='source') +
				(SELECT CASE WHEN ordinal IS NOT (SELECT count(*) FROM executions) THEN -100
					WHEN step='next' AND ordinal=0 THEN ordinal
					WHEN step='last' AND ordinal=1 THEN ordinal
					WHEN step IS NULL AND receipt=1 THEN ordinal ELSE -100 END
				 FROM destination) ELSE 0 END,
			'durableStatus',CASE WHEN '%s'='human' AND COALESCE((SELECT generation FROM latest),1)=1 THEN ''
				WHEN state='running' THEN 'Running' WHEN (SELECT status FROM snapshot)='completed' THEN 'Completed'
				WHEN (SELECT n FROM report)=1 THEN 'Suspended' ELSE '' END,
			'accepted',json((SELECT json_group_array(json_extract(payload,'$.stepId')) FROM executions)),
			'receipt',COALESCE((SELECT receipt FROM destination),0),
			'reports',(SELECT n FROM report),
			'humanResult',(SELECT count(*) FROM work_evidence e JOIN work_attempts a USING(session_id)
				WHERE a.generation=2 AND json_extract(a.payload_json,'$.entry.kind')='rerunFromStep'
				AND json_extract(e.payload_json,'$.kind')='sessionOutcome' AND json_extract(e.payload_json,'$.sessionStatus')='completed')
		) FROM work_tasks WHERE id='task'`, run.mode, run.mode, run.mode, ACTIVE_CLAIM, run.mode))
}

@(private)
slot_json :: proc(run: ^Replay, actor: int) -> string {
	slot := &run.slots[actor]
	approved := slot.frozen.ticket != 0
	token := slot.token != {}
	suffix, suffix_visits, prefix_visits := `["next","last"]`, 2, 3
	if run.mode == "single" {suffix, suffix_visits = `["next"]`, 1}
	if approved {
		suffix, suffix_visits, prefix_visits = slot.frozen.source.remaining, slot.frozen.source.suffix_visits, slot.frozen.source.prefix_visits
	}
	return fmt.tprintf(`{{"approval":%v,"token":%v,"expiresAt":%d,"leaseTtl":%d,
		"frozen":{{"store":1,"host":1,"sourceId":1,"answer":1,"manifest":1,"destination":%d,
		"issuer":1,"instance":1,"ticket":%d,"slot":%d,"generation":2,"commitment":%d,
		"nonce":%d,"lease":%d,"suffix":%s,"prefixVisits":%d,"suffixVisits":%d}}}}`,
		approved, token, slot.expires, slot.ttl, actor, actor, actor-1, actor, actor, actor, suffix, prefix_visits, suffix_visits)
}

@(private)
host_json :: proc(run: ^Replay) -> (projection: string, ok: bool) {
	s := &run.store
	pending := read_sql(s, `SELECT EXISTS(SELECT 1 FROM work_evidence WHERE session_id='source'
		AND json_extract(payload_json,'$.registration')='pending_report')`) or_return
	authority := "0"
	if run.mode == "human" {
		read: bool
		authority, read = read_sql(s, `SELECT count(*) FROM work_decisions JOIN work_decision_applications ON decision_id=id
			WHERE id='human-rerun' AND json_extract(work_decisions.payload_json,'$.producer')='human'`)
		if !read {return "", false}
	}
	restored := i64(0)
	effect := "0"
	if run.active != 0 {
		owner := run.owners[run.active]
		if owner.successor == nil {return "", false}
		variables := tc.json_parse(owner.successor.source.variables, s.allocator) or_return
		member := tc.json_get(variables, "restored") or_return
		restored = tc.counter_of(member) or_return
		read: bool
		effect, read = read_sql(s, fmt.tprintf(`SELECT COALESCE((SELECT CAST(p.payload AS TEXT) -> '$.acceptedOutput.effect'
			FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p
				ON p.root_session_id=e.root_session_id AND p.sha256=e.payload_sha256
			WHERE e.session_id='%s' ORDER BY e.ordinal DESC LIMIT 1),'0')`, owner.session))
		if !read {return "", false}
	}
	return fmt.tprintf(`{{"mode":"%s","closed":%v,"uncertain":%v,"expired":%v,"signed":%v,
		"queuedPending":%v,"validPending":%v,"a":%s,"b":%s,"entries":%d,"sinks":%d,
		"effect":%s,"restored":%d,"humanAuthority":%v,"usedHuman":%v}}`,
		run.mode, run.custody.closed, run.uncertain, run.expired_at != 0, run.signed, pending == "1", run.valid_pending,
		slot_json(run, 1), slot_json(run, 2), run.entries, run.sinks, effect, restored,
		authority == "1", run.human.session != "" && run.human_entry), true
}

@(private)
read_only_operation :: proc(i: Input, reply: Reply) -> bool {
	switch i.op {
	case "prompt", "close", "expire", "reopen", "observe", "ordinary_start",
	     "decide_successor", "authority_decision", "validate_plan", "successor_with_human":
		return true
	case "transfer", "deliver", "enter", "recover", "human_decision", "human_start":
		return reply.disposition == "Refused" || reply.disposition == "Observed" ||
			reply.disposition == "Rolled_Back" || i.cut == "unknown_empty"
	case "save":
		return reply.disposition == "Refused" || reply.disposition == "Rolled_Back"
	}
	return false
}

// Include both the typed columns and raw JSON so unexpected writes outside the
// smaller ITF projection still fail the read-only and transfer rollback cuts.
@(private)
durable_rows :: proc(s: ^Store, omit_publication_marker := false) -> (string, bool) {
	evidence := "payload_json"
	if omit_publication_marker {
		// Settlement records its publication intent in a separate transaction.
		// The save driver checks that exact marker before comparing the rest.
		evidence = `CASE WHEN json_extract(payload_json,'$.custody.entry.kind')='localSuccessor'
			AND json_extract(payload_json,'$.kind')='workflow'
			THEN json_remove(payload_json,'$.registration') ELSE payload_json END`
	}
	return read_sql(s, fmt.tprintf(`SELECT json_array(
		(SELECT json_group_array(encoded) FROM (SELECT json_array(id,payload_json) AS encoded FROM work_intents ORDER BY id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(id,definition_json,payloads_json,digest,source_kind,source_scope,active,revision) AS encoded FROM workflows ORDER BY id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(id,intent_id,state,version,fence,payload_json) AS encoded FROM work_tasks ORDER BY id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(session_id,attempt_id,task_id,state,generation,launch_phase,superseded_by_fence,payload_json) AS encoded FROM work_attempts ORDER BY session_id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(session_id,fence,state,credential_digest,expires_at) AS encoded FROM work_leases ORDER BY session_id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(session_id,generation,owner,phase,execution_id) AS encoded FROM workflow_session_claims ORDER BY session_id,generation)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(id,task_id,session_id,%s) AS encoded FROM work_evidence ORDER BY id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(id,task_id,session_id,status,digest,payload_json) AS encoded FROM work_handovers ORDER BY id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(id,task_id,consumed,payload_json) AS encoded FROM work_pending_reservations ORDER BY id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(id,task_id,session_id,payload_json) AS encoded FROM work_decisions ORDER BY id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(decision_id,payload_json) AS encoded FROM work_decision_applications ORDER BY decision_id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(id,task_id,session_id,payload_json) AS encoded FROM work_findings ORDER BY id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(session_id,pending,pending_handover,cancellation_kind) AS encoded FROM work_cancellations ORDER BY session_id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(session_id,root_session_id,parent_session_id,header_json) AS encoded FROM workflow_runtime_snapshots ORDER BY session_id)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(session_id,ordinal,root_session_id,payload_sha256) AS encoded FROM workflow_runtime_executions ORDER BY session_id,ordinal)),
		(SELECT json_group_array(encoded) FROM (SELECT json_array(root_session_id,sha256,hex(payload)) AS encoded FROM workflow_runtime_payloads ORDER BY root_session_id,sha256))
	)`, evidence))
}
