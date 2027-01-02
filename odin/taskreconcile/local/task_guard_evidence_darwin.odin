#+build darwin
package reconcilestore

import tr ".."
import tc "../../taskcommand"

@(private)
guard_evidence_id :: proc(db: ^Db, attempt: string, ordinal: i64) -> (string, bool) {
	return one_text(db, "SELECT printf('evidence-guard-%s-%lld',?1,?2)", {attempt, ordinal})
}

@(private)
retained_guard_violations :: proc(db: ^Db, task, session: string) -> (out_result: []tc.Guard_Violation, success: bool) {
	rows := text_rows(db, `SELECT json_array(e.id,e.payload_json,COALESCE(a.attempt_id,''))
		FROM work_evidence e LEFT JOIN work_attempts a ON a.task_id=e.task_id AND a.session_id=e.session_id
		WHERE e.task_id=?1 AND e.session_id=?2 AND CASE WHEN json_valid(e.payload_json) THEN
			json_extract(e.payload_json,'$.kind') IS 'guardViolation' ELSE 0 END ORDER BY e.rowid`, {task, session}) or_return
	result, allocation := make([]tc.Guard_Violation, len(rows), db.allocator)
	if allocation != nil {return nil, false}
	last_ordinal: u64
	for row, i in rows {
		fields := policy_tuple(db, row, 3) or_return
		payload := tc.json_parse(fields[1].text, db.allocator) or_return
		attempt := tc.json_string(payload, "attemptId") or_return
		bound_task := tc.json_string(payload, "taskId") or_return
		bound_session := tc.json_string(payload, "sessionId") or_return
		ordinal_json := tc.json_get(payload, "ordinal") or_return
		progress_json := tc.json_get(payload, "progressOrdinal") or_return
		if ordinal_json.kind != .Number || progress_json.kind != .Number {return nil, false}
		ordinal := tc.version_of(ordinal_json.text) or_return
		progress := tc.version_of(progress_json.text) or_return
		if attempt == "" || attempt != fields[2].text || bound_task != task || bound_session != session ||
		   ordinal > u64(tc.MAX_COUNTER) || (i > 0 && ordinal <= last_ordinal) || progress > tc.MAX_STEP_VISITS {return nil, false}
		last_ordinal = ordinal
		expected_id := guard_evidence_id(db, attempt, i64(ordinal)) or_return
		if expected_id != fields[0].text {return nil, false}
		stamp := tc.json_string(payload, "createdAt") or_return
		_ = tr.parse_rfc3339(stamp) or_return
		name := tc.json_string(payload, "code") or_return
		gate := tc.json_get(payload, "gateId") or_return
		if gate.kind != .String && gate.kind != .Null {return nil, false}
		matched := false
		for code_name, code in tc.GUARD_CODE_NAMES {
			if name == code_name && name != "" {
				result[i] = {code = tc.Guard_Code(code), gate_id = gate.text}
				matched = true
				break
			}
		}
		if !matched {return nil, false}
	}
	return result, true
}

// The local admission and session writer are the only producers of this
// namespace. Validate identity and monotone evidence ordinals before appending.
@(private)
guard_evidence_count :: proc(db: ^Db, owner: Run_Owner) -> (out_result: i64, success: bool) {
	count := one_integer(db, `WITH recorded AS (
		SELECT id,payload_json,row_number() OVER (ORDER BY rowid)-1 AS ordinal FROM work_evidence
		WHERE task_id=?1 AND session_id=?2 AND CASE WHEN json_valid(payload_json) THEN
			json_extract(payload_json,'$.kind') IN ('guardViolation','guardEvidenceUnavailable') ELSE 0 END
	) SELECT CASE WHEN COALESCE(sum(CASE WHEN id IS printf('evidence-guard-%s-%lld',?3,ordinal)
		AND json_extract(payload_json,'$.ordinal') IS ordinal AND json_extract(payload_json,'$.attemptId') IS ?3
		AND json_extract(payload_json,'$.sessionId') IS ?2 AND json_extract(payload_json,'$.taskId') IS ?1
		THEN 0 ELSE 1 END),0)=0 THEN count(*) ELSE -1 END FROM recorded`, {owner.task, owner.session, owner.attempt}) or_return
	return count, count >= 0
}

@(private)
insert_guard_evidence :: proc(db: ^Db, owner: Run_Owner, ordinal: ^i64, kind, name, gate, stamp: string,
                              progress: u64, match_any_checkpoint: bool) -> bool {
	if name == "" || stamp == "" || progress > tc.MAX_STEP_VISITS {return false}
	existing := one_integer(db, `SELECT count(*) FROM work_evidence WHERE task_id=?1 AND session_id=?2
		AND CASE WHEN json_valid(payload_json) THEN json_extract(payload_json,'$.kind') IS ?3
		AND COALESCE(json_extract(payload_json,'$.code'),json_extract(payload_json,'$.fact')) IS ?4
		AND json_extract(payload_json,'$.gateId') IS NULLIF(?5,'')
		AND json_extract(payload_json,'$.attemptId') IS ?6
		AND (?8=1 OR json_extract(payload_json,'$.progressOrdinal') IS ?7) ELSE 0 END`,
		{owner.task, owner.session, kind, name, gate, owner.attempt, i64(progress), i64(match_any_checkpoint)}) or_return
	if existing > 1 && !match_any_checkpoint {return false}
	if existing != 0 {return true}
	if ordinal^ >= tc.MAX_COUNTER {return false}
	id := guard_evidence_id(db, owner.attempt, ordinal^) or_return
	run(db, `INSERT INTO work_evidence(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,
		json_set(json_object('attemptId',?4,'taskId',?2,'sessionId',?3,'kind',?5,
			'gateId',NULLIF(?7,''),'createdAt',?8,'ordinal',?9,'progressOrdinal',?10),
			CASE WHEN ?5='guardViolation' THEN '$.code' ELSE '$.fact' END,?6))`,
		{id, owner.task, owner.session, owner.attempt, kind, name, gate, stamp, ordinal^, i64(progress)}, 1) or_return
	ordinal^ += 1
	return true
}

@(private)
write_guard_assessment :: proc(db: ^Db, owner: Run_Owner, assessment: tc.Policy_Assessment, progress: u64,
                               stamp: string, stop: bool, checkpoint := false) -> bool {
	if len(assessment.violations) == 0 && len(assessment.missing) == 0 && !stop {return true}
	ordinal := guard_evidence_count(db, owner) or_return
	retained: []tc.Guard_Violation
	if !checkpoint {retained = retained_guard_violations(db, owner.task, owner.session) or_return}
	for violation in assessment.violations {
		seen := false
		for row in retained {
			if row == violation {seen = true; break}
		}
		if !insert_guard_evidence(db, owner, &ordinal, "guardViolation", tc.GUARD_CODE_NAMES[violation.code],
			violation.gate_id, stamp, progress, seen) {return false}
	}
	if !checkpoint {
		for fact in assessment.missing {
			if !insert_guard_evidence(db, owner, &ordinal, "guardEvidenceUnavailable", tc.MISSING_POLICY_FACT_NAMES[fact],
				"", stamp, progress, false) {return false}
		}
	}
	if !stop {return true}
	id := one_text(db, "SELECT 'decision-report-' || ?1", {owner.attempt}) or_return
	caused_by := one_text(db, `SELECT json_group_array(id) FROM
		(SELECT id FROM work_evidence WHERE task_id=?1 AND session_id=?2
		AND CASE WHEN json_valid(payload_json) THEN json_extract(payload_json,'$.kind') IN
			('guardViolation','guardEvidenceUnavailable') AND json_extract(payload_json,'$.attemptId') IS ?3 ELSE 0 END
		ORDER BY rowid)`, {owner.task, owner.session, owner.attempt}) or_return
	if caused_by == "[]" {return false}
	return run(db, `INSERT INTO work_decisions(id,task_id,session_id,payload_json) VALUES(?1,?2,?3,
		json_object('id',?1,'task_id',?2,'attempt_id',?4,'producer','system',
			'kind',json_object('kind','stop','violation','terminal guard violation'),
			'reason','terminal guard violation','caused_by',json(?5),'created_at',?6))`,
		{id, owner.task, owner.session, owner.attempt, caused_by, stamp}, 1)
}
