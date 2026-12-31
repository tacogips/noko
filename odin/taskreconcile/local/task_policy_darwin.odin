#+build darwin
package reconcilestore

import "core:strings"
import tr ".."
import tc "../../taskcommand"

@(private)
POLICY_EVIDENCE_UNVERIFIED :: "task policy evidence could not be verified"

@(private)
needs_gate_projection :: proc(task: tc.Json) -> bool {
	completion, _ := tc.json_get(task, "completion")
	gates, _ := tc.json_get(completion, "gates")
	for gate in gates.items {
		required, _ := tc.json_get(gate, "required")
		if required.kind != .Bool || required.boolean {return true}
	}
	return false
}

@(private)
policy_attempt :: proc(db: ^Db, task: string, attempt: Attempt_Row) -> (out_result: tc.Json, success: bool) {
	value := tc.json_parse(attempt.payload, db.allocator) or_return
	task_id := tc.json_string(value, "taskId") or_return
	id := tc.json_string(value, "id") or_return
	session := tc.json_string(value, "sessionId") or_return
	if task_id != task || id != attempt.id || session != attempt.session || id == "" || session == "" {return {}, false}
	return value, true
}

@(private)
elapsed_ms :: proc(now, start: tr.Instant) -> tc.Count_Fact {
	if start.seconds < 0 || now.seconds < start.seconds || tr.before(now, start) ||
	   now.nanos >= 1_000_000_000 || start.nanos >= 1_000_000_000 {return {}}
	seconds := u64(now.seconds - start.seconds)
	nanos := i64(now.nanos) - i64(start.nanos)
	if nanos < 0 {
		seconds -= 1
		nanos += tr.NANOS_PER_SECOND
	}
	fraction := u64(nanos / 1_000_000)
	if seconds > (max(u64) - fraction) / 1000 {return {}}
	return {known = true, value = seconds * 1000 + fraction}
}

@(private)
session_facts :: proc(db: ^Db, id: string, limit := max(int)) -> (out: tc.Session_Facts) {
	for table in ([]string{"workflow_runtime_snapshots", "workflow_runtime_executions", "workflow_runtime_payloads"}) {
		present, ok := has_table(db, table)
		if !ok || !present {return}
	}
	session, loaded := load_session(db, id, limit)
	if !loaded || session.root != id {return}
	executions, allocation := make([]tc.Json, len(session.payloads), db.allocator)
	if allocation != nil {return}
	for payload, i in session.payloads {
		parsed, ok := tc.json_parse(payload, db.allocator)
		if !ok {return}
		executions[i] = parsed
	}
	header, read := one_text(db, `SELECT json_array(COALESCE(json_extract(header_json,'$.createdAt'),''),
		COALESCE(json_extract(header_json,'$.failureKind'),'')) FROM workflow_runtime_snapshots
		WHERE session_id=?1 AND root_session_id=?1 AND parent_session_id IS NULL
		AND json_extract(header_json,'$.parentSessionId') IS NULL`, {id})
	if !read {return}
	fields, parsed := tc.json_parse(header, db.allocator)
	if !parsed || len(fields.items) != 2 {return}
	out = {loaded = true, status = session.status, failure_kind = fields.items[1].text, executions = executions}
	if created, timed := tr.parse_rfc3339(fields.items[0].text); timed {
		elapsed := elapsed_ms(session.updated, created)
		out.timed, out.duration_ms = elapsed.known, elapsed.value
	}
	return
}

@(private)
policy_tuple :: proc(db: ^Db, text: string, width: int) -> (out_result: []tc.Json, success: bool) {
	row := tc.json_parse(text, db.allocator) or_return
	if row.kind != .Array || len(row.items) != width {return nil, false}
	for field in row.items {
		if field.kind != .String {return nil, false}
	}
	return row.items, true
}

@(private)
policy_decisions :: proc(db: ^Db, task, session: string, input: ^tc.Acceptance_Input, exclude := false) -> bool {
	texts := text_rows(db, `SELECT json_array(d.id,d.payload_json,COALESCE(d.session_id,''),
		'' || COALESCE((SELECT json_array(a.attempt_id,a.session_id,
			CASE WHEN json_type(a.payload_json,'$.launch.reservedAt') IS 'text'
			THEN json_extract(a.payload_json,'$.launch.reservedAt') ELSE '' END)
		FROM work_attempts a JOIN work_evidence e ON e.session_id=a.session_id AND e.task_id=a.task_id
		WHERE a.session_id=d.session_id AND a.task_id=d.task_id AND a.generation=1
		AND CASE WHEN json_valid(a.payload_json) AND json_valid(e.payload_json) THEN
			json_extract(a.payload_json,'$.entry.kind') IS 'start' AND
			json_extract(e.payload_json,'$.kind') IS 'workflow'
			AND json_extract(e.payload_json,'$.custody') IS json_extract(a.payload_json,'$.custody')
			AND json_type(e.payload_json,'$.custody') IS 'object'
			AND json_extract(e.payload_json,'$.attemptId') IS a.attempt_id
			AND json_extract(e.payload_json,'$.startDecisionId') IS d.id
		ELSE 0 END
		GROUP BY a.attempt_id HAVING count(*)=1),''))
		FROM work_decisions d WHERE d.task_id=?1
		AND (?2='' OR (d.session_id IS ?2)=?3) ORDER BY d.id`, {task, session, i64(!exclude)},
		tc.MAX_STEP_VISITS + 1 if session != "" && !exclude else max(int)) or_return
	out, allocation := make([]tc.Row_Text, len(texts), db.allocator)
	if allocation != nil {return false}
	bindings, binding_error := make([]tc.Runner_Start_Binding, len(texts), db.allocator)
	if binding_error != nil {return false}
	count := 0
	for text, i in texts {
		fields := policy_tuple(db, text, 4) or_return
		out[i] = {id = fields[0].text, payload = fields[1].text}
		if fields[3].text != "" {
			bound := policy_tuple(db, fields[3].text, 3) or_return
			bindings[count] = {decision_id = out[i].id, task_id = task, attempt_id = bound[0].text,
				session_id = bound[1].text, row_session = fields[2].text, created_at = bound[2].text}
			count += 1
		}
	}
	input.decisions, input.runner_starts = out, bindings[:count]
	return true
}

@(private)
task_policy_facts :: proc(db: ^Db, task: string, stored: tc.Json, session: string, outcome: tc.Json, phase: tc.Policy_Phase) -> (out_result: tc.Acceptance_Input, success: bool) {
	input := tc.Acceptance_Input{task_id = task, task = stored, outcome = outcome}
	policy, supported := tc.run_policy(stored)
	count := one_integer(db, "SELECT count(*) FROM work_attempts WHERE task_id=?1 AND (?2='' OR session_id<>?2)", {task, session}) or_return
	if count < 0 {return {}, false}
	input.prior_count = {known = true, value = u64(count)}
	evidence, evidence_table_ok := has_table(db, "work_evidence")
	if !evidence_table_ok {return {}, false}

	if phase == .Human || phase == .Report {
		if evidence {
			input.evidence = text_rows(db, `SELECT payload_json FROM work_evidence WHERE task_id=?1 AND session_id=?2
				AND CASE WHEN json_valid(payload_json) THEN json_extract(payload_json,'$.kind') IN ('gate','verification') ELSE 1 END
				ORDER BY rowid`, {task, session}) or_return
			if phase == .Human {
				fresh := one_integer(db, `SELECT count(*) FROM work_evidence WHERE task_id=?1 AND session_id=?2
					AND CASE WHEN json_valid(payload_json) THEN json_extract(payload_json,'$.kind') IS 'sessionOutcome'
					AND json_extract(payload_json,'$.policyProjection') IS 1 ELSE 0 END`, {task, session}) or_return
				input.fresh_projection = fresh > 0
			}
			input.retained = retained_guard_violations(db, task, session) or_return
		}
		if present := has_table(db, "work_findings") or_return; present {
			rows := text_rows(db, "SELECT json_array(id,payload_json) FROM work_findings WHERE task_id=?1 ORDER BY id", {task}) or_return
			findings, allocation := make([]tc.Row_Text, len(rows), db.allocator)
			if allocation != nil {return {}, false}
			for row, i in rows {
				fields := policy_tuple(db, row, 2) or_return
				findings[i] = {id = fields[0].text, payload = fields[1].text}
			}
			input.findings = findings
		}
		current, _ := tc.acceptance_needs(stored)
		if current || input.fresh_projection || phase == .Report {
			input.current = session_facts(db, session, tc.MAX_STEP_VISITS if phase == .Report || input.fresh_projection else max(int))
		}
	}
	if supported && policy.max_proposals.enabled && phase != .Live {
		policy_decisions(db, task, "", &input) or_return
	}
	convergence := policy.max_visits.enabled || policy.max_rounds.enabled
	if supported && (policy.max_wall_ms.enabled || policy.max_tokens.enabled || convergence) {
		if count > i64(max(int)) {return input, true}
		rows := text_rows(db, `SELECT json_array(COALESCE(a.attempt_id,''),a.session_id,
			COALESCE(a.payload_json,''),CAST(a.generation AS TEXT),COALESCE(CAST((
				SELECT count(*) FROM work_evidence e WHERE e.task_id=a.task_id AND e.session_id=a.session_id
				AND CASE WHEN json_valid(e.payload_json) THEN json_extract(e.payload_json,'$.kind') IS 'sessionOutcome'
				AND json_extract(e.payload_json,'$.gateHistory') IS 'corrupt' ELSE 0 END
			) AS TEXT),'0')) FROM work_attempts a
			WHERE a.task_id=?1 AND (?2='' OR a.session_id<>?2) ORDER BY a.generation,a.attempt_id`, {task, session}, int(count)) or_return
		if i64(len(rows)) != count {return {}, false}
		prior, allocation := make([]tc.Prior_Attempt, len(rows), db.allocator)
		if allocation != nil {return {}, false}
		last_generation: u64
		for row, i in rows {
			fields := policy_tuple(db, row, 5) or_return
			generation, valid := tc.version_of(fields[3].text)
			prior[i] = {id = fields[0].text, session = fields[1].text, payload = fields[2].text}
			if !valid || generation <= last_generation || (convergence && fields[4].text != "0") {
				prior[i].payload = ""
				if i > 0 && generation == last_generation {prior[i - 1].payload = ""}
			}
			last_generation = generation
			if policy.max_wall_ms.enabled || policy.max_tokens.enabled {
				prior[i].stored = session_facts(db, fields[1].text)
				if policy.max_wall_ms.enabled && evidence {
					stored_guard_wall_usage(db, task, fields[1].text, fields[0].text, &prior[i].stored) or_return
				}
			}
		}
		input.prior = prior
	}
	if db.failed != "" {return {}, false}
	return input, true
}

@(private)
report_settlement :: proc(db: ^Db, owner: Run_Owner, row: Task_Row, facts: tc.Settle_Facts, outcome: string, now: tr.Instant, sample: ^Run_Guard_Measurement) -> (tc.Policy_Settlement, tc.Policy_Assessment, bool, u64, string) {
	if facts.status != .Completed && facts.status != .Failed {
		return {settlement = tc.settle(facts)}, {}, false, 0, ""
	}
	task, parsed_task := tc.json_parse(row.payload, db.allocator)
	if !parsed_task || task.kind != .Object {return {}, {}, false, 0, POLICY_EVIDENCE_UNVERIFIED}
	policy, supported := tc.run_policy(task)
	if !supported || (owner.successor == nil && policy != owner.policy) {
		return {}, {}, false, 0, POLICY_EVIDENCE_UNVERIFIED
	}
	if owner.successor != nil && (policy.active || needs_gate_projection(task)) {
		return {}, {}, false, 0, REGISTRATION_UNVERIFIED
	}
	if !needs_gate_projection(task) && !policy.active {
		plain_facts := facts
		if facts.status == .Completed {
			candidate, allocation := strings.concatenate({`{"outcome":`, outcome, `}`}, db.allocator)
			if allocation != nil {return {}, {}, false, 0, "cannot allocate candidate outcome"}
			checked_row := row
			plain, read := plain_accept_clear(db, owner.task, &checked_row, &Attempt_Row{payload = candidate})
			automatic, flag := one_integer(db, "SELECT COALESCE(json_extract(?1,'$.completion.requiresHumanAccept'),0)=0", {row.payload})
			if !read || !flag {return {}, {}, false, 0, db_message(db)}
			plain_facts.completion_clear = plain && automatic == 1
		}
		return {settlement = tc.settle(plain_facts)}, {}, false, 0, ""
	}
	latest, found, read := latest_attempt(db, owner.task)
	if !read || !found || latest.id != owner.attempt || latest.session != owner.session ||
	   latest.generation != owner.generation {return {}, {}, false, 0, POLICY_EVIDENCE_UNVERIFIED}
	if _, bound := policy_attempt(db, owner.task, latest); !bound {return {}, {}, false, 0, POLICY_EVIDENCE_UNVERIFIED}
	parsed, valid := tc.json_parse(outcome, db.allocator)
	if !valid {return {}, {}, false, 0, POLICY_EVIDENCE_UNVERIFIED}
	input, loaded := task_policy_facts(db, owner.task, task, owner.session, parsed, .Report)
	if !loaded {return {}, {}, false, 0, db_message(db)}
	progress := u64(len(input.current.executions))
	elapsed: tc.Count_Fact
	if policy.active {
		stored, checked := read_run_guard_progress(db, owner)
		if !checked || !input.current.loaded || !verify_guard_prefix(db, owner, stored.ordinal) {
			return {}, {}, false, 0, POLICY_EVIDENCE_UNVERIFIED
		}
		if policy.max_wall_ms.enabled {
			elapsed = elapsed_ms(now, stored.created)
			if sample != nil {elapsed = merge_guard_clock(sample.wall_ms, elapsed)}
			// Fold the lower bound even if one clock is unavailable. Restore
			// the missing fact before deciding whether the report can clear.
			input.current.timed, input.current.duration_ms = true, elapsed.value
			if !pin_guard_wall_usage(db, owner, elapsed) {return {}, {}, false, 0, db_message(db)}
		}
		progress = stored.ordinal
	}
	assessment := tc.assess_run(input, .Report, db.allocator)
	if assessment.validity == .Valid && policy.active {
		missing: bit_set[tc.Missing_Policy_Fact]
		if policy.max_wall_ms.enabled && !elapsed.known {missing += {.Wall_Clock}}
		if policy.monitors_local && sample != nil && !sample.idle_ms.known {missing += {.Inactivity}}
		if missing != {} {
			for fact in assessment.missing {missing += {fact}}
			ordered, allocation := make([]tc.Missing_Policy_Fact, card(missing), db.allocator)
			if allocation != nil {return {}, {}, false, 0, POLICY_EVIDENCE_UNVERIFIED}
			at := 0
			for fact in tc.Missing_Policy_Fact {
				if fact in missing {ordered[at] = fact; at += 1}
			}
			assessment.missing = ordered
		}
	}
	return tc.settle_with_policy(facts, assessment), assessment, true, progress, ""
}
