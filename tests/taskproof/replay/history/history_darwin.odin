package history

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import tc "../../../../odin/taskcommand"
import local "../../../../odin/taskreconcile/local"
import q "../../../../vendor/raven/quint-odin"

@(private)
Fixture :: struct {
	mode: tc.Policy_Phase,
	visits: int,
	budget: int,
	prior, needs_h, broken_prior, broken_ledger: bool,
	roots: string,
}

@(private)
fixture_of :: proc(name: string) -> (value_out: Fixture, success: bool) {
	f := Fixture{mode = .Candidate, visits = 2, prior = true, roots = "e"}
	switch name {
	case "first": f.prior, f.budget = false, 3
	case "prior_last": f.budget = 1
	case "solo", "single": f.visits = 1
	case "solo_budget": f.visits, f.budget = 1, 3
	case "round", "different", "reset", "unknown_run": f.visits = 4
	case "order", "reverse": f.mode, f.needs_h = .Report, true
	case "repeat": f.mode, f.visits = .Report, 1
	case "stale": f.mode, f.roots = .Report, "e_new"
	case "duplicate": f.mode, f.roots = .Report, "e_e"
	case "missing_prior": f.broken_prior = true
	case "corrupt": f.mode, f.broken_ledger = .Report, true
	case "empty_report": f.mode, f.prior, f.roots = .Report, false, ""
	case "human", "human_clear": f.mode = .Human
	case: return {}, false
	}
	return f, true
}

@(private)
Replay :: struct {
	store: Store,
	fixture: Fixture,
	name, phase: string,
	rows: [dynamic]Judgment,
	durable, baseline: Snapshot,
	result: Output,
	owner: local.Run_Owner,
	closed_rows: Durable_Rows,
}

@(private)
join_json :: proc(objects: []string, a: mem.Allocator) -> (value_out: string, success: bool) {
	items, err := strings.join(objects, ",", a)
	if err != nil {return "", false}
	list, allocation := strings.concatenate({"[", items, "]"}, a)
	return list, allocation == nil
}

@(private)
set_list :: proc(w: ^Replay, s: Site, value: string, current := false) -> bool {
	id := "session" if current else "predecessor"
	return exec_sql(w.store, s, `UPDATE work_attempts SET
		payload_json=json_set(payload_json,'$.outcome.gateResults',json(?1)) WHERE session_id=?2`, value, id)
}

@(private)
seed_prior :: proc(w: ^Replay, s: Site, admission_version, admission_fence: string) -> bool {
	// A reconciled predecessor and an applied human rerun are fixture inputs.
	exec_sql(w.store, s, `INSERT INTO work_attempts VALUES('predecessor','prior','t','reconciled',1,'settled',CAST(?1 AS INTEGER),
		json_object('id','prior','taskId','t','sessionId','predecessor','state','reconciled','generation',1,
			'outcome',json_object('sessionStatus','completed','gateResults',json('[]'))))`, admission_fence) or_return
	exec_sql(w.store, s, `INSERT INTO work_decisions VALUES('rerun','t','predecessor',
		'{"producer":"human","kind":{"kind":"rerun","from_step_id":null},"attempt_id":"prior","caused_by":[]}')`) or_return
	exec_sql(w.store, s, `INSERT INTO work_decision_applications VALUES('rerun',
		json_object('attemptId','prior','taskId','t','toVersion',CAST(?1 AS INTEGER)))`, admission_version) or_return
	return exec_sql(w.store, s, `UPDATE work_tasks SET state='scheduled',version=CAST(?1 AS INTEGER),fence=CAST(?2 AS INTEGER),
		payload_json=json_set(payload_json,'$.state','scheduled','$.version',CAST(?1 AS INTEGER),'$.fence',CAST(?2 AS INTEGER))`,
		admission_version, admission_fence)
}

@(private)
select_fixture :: proc(w: ^Replay, s: Site, name: string) -> bool {
	f, known := fixture_of(name)
	if !known {return fail(s, "input.fixture", "History fixture", name)}
	w.fixture, w.name = f, name
	a := w.store.allocator
	budget := ""
	if f.budget != 0 {budget = fmt.aprintf(`,"budget":{{"maxAttempts":%d}}`, f.budget, allocator = a)}
	guard := fmt.aprintf(`{{"onViolation":"warn","lease":{{"ttlMs":60000,"heartbeatMs":15000}},"convergence":{{"maxGateVisits":%d,"maxRepeatedFindingRounds":2}}%s}}`,
		f.visits, budget, allocator = a)
	second := `,{"id":"h","stepId":"review","required":true}` if f.needs_h else ""
	completion := fmt.aprintf(`{{"gates":[{{"id":"g","stepId":"review","required":true}}%s],"verification":[],"acceptance":[],"requiresHumanAccept":false}}`,
		second, allocator = a)
	exec_sql(w.store, s, `UPDATE work_tasks SET payload_json=json_set(payload_json,'$.guard',json(?1),'$.completion',json(?2))`,
		guard, completion) or_return
	if f.prior {
		if f.mode == .Candidate {
			seed_prior(w, s, "4", "2") or_return
			if f.broken_prior {
				exec_sql(w.store, s, `UPDATE work_attempts SET payload_json=json_remove(payload_json,'$.outcome') WHERE session_id='predecessor'`) or_return
			}
		} else {
			seed_prior(w, s, "1", "0") or_return
			// Provide readable nonempty history for the setup admission.
			// The selected report fixture starts with an empty predecessor.
			gate := gate_json({"setup", "e", "review", "accepted", ""}, a)
			list := join_json({gate}, a) or_return
			set_list(w, s, list) or_return
		}
	}
	if f.mode != .Candidate {
		req := request(w.store, s, 1) or_return
		owner, message, disposition := local.run_admit_registered(w.store.path, req, NOW, {}, a)
		same(s, "setup.admission.error", "", message) or_return
		same(s, "setup.admission.disposition", tc.Admission_Disposition.Committed, disposition) or_return
		w.owner = owner
		if f.prior {set_list(w, s, "[]") or_return}
		same(s, "setup.delivery", "", local.run_deliver(w.store.path, owner, owner.credential, owner.launch_token, NOW, a)) or_return
		execution_ids := [2]string{"e", ""}
		switch f.roots {
		case "": execution_ids[0] = ""
		case "e_new": execution_ids[1] = "new"
		case "e_e": execution_ids[1] = "e"
		}
		for id in execution_ids {
			if id == "" {break}
			payload := fmt.aprintf(`{{"executionId":"%s","backend":"local","stepId":"review","status":"completed","acceptedOutput":{{"value":1}}}}`,
				id, allocator = a)
			same(s, "setup.execution", "", local.run_record(w.store.path, owner,
				{session = owner.session, status = .Running, payload = payload}, NOW, a)) or_return
		}
		if f.roots == "" {
			same(s, "setup.session.running", "", local.run_record(w.store.path, owner,
				{session = owner.session, status = .Running}, NOW, a)) or_return
		}
		if f.broken_ledger {
			exec_sql(w.store, s, `INSERT INTO work_evidence VALUES('corrupt','t','session','{"kind":"gate","payload":{}}')`) or_return
		}
		mark_stopped(w, s) or_return
		if f.mode == .Human {
			receipt, failure, refusal := settle(w)
			same(s, "setup.human.error", "", failure) or_return
			same(s, "setup.human.refusal", tc.Run_Refusal.None, refusal) or_return
			same(s, "setup.human.state", "needsDecision", receipt.task_state) or_return
			check_receipt(s, w.owner, receipt) or_return
		}
	}
	w.durable = read_task(w.store, s) or_return
	w.baseline = w.durable
	w.phase = "append"
	return true
}

@(private)
append_row :: proc(w: ^Replay, s: Site, j: Judgment) -> bool {
	if (j.gate != "g" && j.gate != "h") || j.step != "review" || j.execution != "e" ||
	   (j.verdict != "accepted" && j.verdict != "rejected" && j.verdict != "needs_work") ||
	   (j.finding != "" && j.finding != "A" && j.finding != "B") ||
	   (j.verdict == "accepted" && j.finding != "") || len(w.rows) >= 3 {
		return fail(s, "input.row", "bounded History judgment", j)
	}
	i := len(w.rows)
	if _, allocation := append(&w.rows, j); allocation != nil {return fail(s, "input.row", "allocated judgment", allocation)}
	a := w.store.allocator
	if w.fixture.mode != .Candidate {
		// Reverse-sorted evidence IDs distinguish insertion order from key order.
		id := fmt.aprintf("judgment-%d", 3-i, allocator = a)
		exec_sql(w.store, s, `INSERT INTO work_evidence VALUES(?1,'t','session',json_object('kind','gate','payload',json(?2)))`,
			id, gate_json(j, a)) or_return
	}
	if w.fixture.mode != .Report {
		raw: [3]string
		for row, k in w.rows {raw[k] = gate_json(row, a)}
		list := join_json(raw[:len(w.rows)], a) or_return
		set_list(w, s, list, w.fixture.mode == .Human) or_return
	}
	return true
}

@(private)
facts_from_store :: proc(w: ^Replay, s: Site, phase: tc.Policy_Phase) -> (value_out: tc.Acceptance_Input, success: bool) {
	store, a := w.store, w.store.allocator
	input := tc.Acceptance_Input{task_id = "t", prior_count = {known = true}}
	input.task = read_json(store, s, "SELECT payload_json FROM work_tasks WHERE id='t'") or_return
	history := read_json(store, s, `SELECT json_group_array(json_array(attempt_id,session_id,payload_json))
		FROM (SELECT * FROM work_attempts WHERE session_id<>'session' ORDER BY generation,attempt_id)`) or_return
	prior, allocation := make([]tc.Prior_Attempt, len(history.items), a)
	if allocation != nil {return {}, fail(s, "prior", "allocated rows", allocation)}
	for row, i in history.items {
		if len(row.items) != 3 {return {}, fail(s, "prior.row", "three columns", row)}
		prior[i] = {id = row.items[0].text, session = row.items[1].text, payload = row.items[2].text}
	}
	input.prior, input.prior_count.value = prior, u64(len(prior))
	if phase == .Candidate {return input, true}
	executions := read_json(store, s, `SELECT json_group_array(json(payload)) FROM (
		SELECT CAST(p.payload AS TEXT) AS payload FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p
		ON e.root_session_id=p.root_session_id AND e.payload_sha256=p.sha256 WHERE e.session_id='session' ORDER BY e.ordinal)`) or_return
	status, failure, message := local.run_session_state(store.path, w.owner.session, a)
	same(s, "session.read", "", message) or_return
	same(s, "session.failure", "", failure) or_return
	// The report operation supplies a completed final record. Every execution
	// is read from its durable prefix before final publication.
	expected := tc.Session_Status.Running if phase == .Report else tc.Session_Status.Completed
	same(s, "session.prefix.status", expected, status) or_return
	input.current = {loaded = true, status = "completed", executions = executions.items}
	input.outcome = tc.json_parse(`{"sessionStatus":"completed"}`, a) or_return
	if phase == .Human {
		input.outcome = read_json(store, s, "SELECT json_extract(payload_json,'$.outcome') FROM work_attempts WHERE session_id='session'") or_return
		input.current.status = tc.SESSION_STATUS_NAMES[status]
		evidence := read_json(store, s, `SELECT payload_json FROM work_evidence
			WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.kind')='sessionOutcome'`,
			w.owner.task, w.owner.session) or_return
		projection, found := tc.json_get(evidence, "policyProjection")
		input.fresh_projection = found && projection.kind == .Number && projection.text == "1"
		same(s, "human.policyProjection", true, input.fresh_projection) or_return
	}
	evidence := read_json(store, s, `SELECT json_group_array(payload_json) FROM
		(SELECT payload_json FROM work_evidence WHERE session_id='session' AND json_extract(payload_json,'$.kind')='gate' ORDER BY rowid)`) or_return
	lines, err := make([]string, len(evidence.items), a)
	if err != nil {return {}, fail(s, "evidence", "allocated rows", err)}
	for row, i in evidence.items {lines[i] = row.text}
	input.evidence = lines
	return input, true
}

@(private)
mark_stopped :: proc(w: ^Replay, s: Site) -> bool {
	return same(s, "owner.stop_proof", "", local.run_mark_stopped(w.store.path, w.owner, NOW, w.store.allocator))
}

@(private)
check_receipt :: proc(s: Site, owner: local.Run_Owner, receipt: local.Run_Receipt) -> bool {
	return same(s, "report.receipt.task", owner.task, receipt.task) &&
		same(s, "report.receipt.attempt", owner.attempt, receipt.attempt) &&
		same(s, "report.receipt.session", owner.session, receipt.session) &&
		same(s, "report.receipt.status", tc.Session_Status.Completed, receipt.status) &&
		same(s, "report.receipt.exit", tc.EXIT_SUCCESS,
			tc.run_exit_code(receipt.status, receipt.failure, false, false, receipt.handover != ""))
}

@(private)
settle :: proc(w: ^Replay) -> (local.Run_Receipt, string, tc.Run_Refusal) {
	final := local.Run_Record{session = w.owner.session, status = .Completed}
	return local.run_settle(w.store.path, w.owner, NOW, w.store.allocator, final_record = &final)
}

@(private)
observe_result :: proc(w: ^Replay, s: Site, phase: tc.Policy_Phase) -> bool {
	facts := facts_from_store(w, s, phase) or_return
	before := read_task(w.store, s) or_return
	a := w.store.allocator
	w.result = assess(s, facts, phase, before, len(w.rows), a) or_return
	return true
}

@(private)
report_projection :: proc(w: ^Replay, s: Site, task: Snapshot) -> (value_out: Output, success: bool) {
	store, a := w.store, w.store.allocator
	out := Output{state = task.phase, clear = task.phase == "succeeded"}
	payload := query(store, s, "SELECT payload_json FROM work_attempts WHERE session_id='session'", true) or_return
	attempt, parsed := tc.json_parse(payload, a)
	if !parsed {return {}, fail(s, "durable.attempt", "valid attempt JSON", payload)}
	same(s, "durable.attempt.id", w.owner.attempt, json_text(attempt, "id")) or_return
	same(s, "durable.attempt.task", w.owner.task, json_text(attempt, "taskId")) or_return
	same(s, "durable.attempt.session", w.owner.session, json_text(attempt, "sessionId")) or_return
	outcome := json_member(attempt, "outcome")
	same(s, "durable.outcome.status", "completed", json_text(outcome, "sessionStatus")) or_return
	status, failure, error := local.run_session_state(store.path, w.owner.session, a)
	same(s, "durable.session.error", "", error) or_return
	same(s, "durable.session.status", tc.Session_Status.Completed, status) or_return
	same(s, "durable.session.failure", "", failure) or_return
	evidence := read_json(store, s, `SELECT payload_json FROM work_evidence
		WHERE task_id=?1 AND session_id=?2 AND json_extract(payload_json,'$.kind')='sessionOutcome'`,
		w.owner.task, w.owner.session) or_return
	same(s, "durable.outcome.attempt", w.owner.attempt, json_text(evidence, "attemptId")) or_return
	same(s, "durable.outcome.evidenceStatus", "completed", json_text(evidence, "sessionStatus")) or_return
	same(s, "durable.outcome.policyProjection", tc.Json_Kind.Number, json_member(evidence, "policyProjection").kind) or_return
	same(s, "durable.outcome.policyProjection", "1", json_member(evidence, "policyProjection").text) or_return
	expected_history := "sound"
	for fact in w.result.missing {
		if fact == "gateEvidence" {expected_history = "corrupt"}
	}
	same(s, "durable.outcome.gateHistory", expected_history, json_text(evidence, "gateHistory")) or_return
	gates := json_member(outcome, "gateResults")
	same(s, "durable.outcome.gateResults.kind", tc.Json_Kind.Array, gates.kind) or_return
	out.rows = gate_rows(s, gates.items, a) or_return
	costs := json_member(outcome, "costs")
	same(s, "durable.outcome.costs.kind", tc.Json_Kind.Array, costs.kind) or_return
	executions := read_json(store, s, `SELECT json_group_array(json_extract(payload,'$.executionId')) FROM (
		SELECT CAST(p.payload AS TEXT) AS payload FROM workflow_runtime_executions e JOIN workflow_runtime_payloads p
		ON e.root_session_id=p.root_session_id AND e.payload_sha256=p.sha256 WHERE e.session_id='session' ORDER BY e.ordinal)`) or_return
	same(s, "durable.outcome.costs.count", len(executions.items), len(costs.items)) or_return
	for execution, i in executions.items {
		same(s, "durable.outcome.cost.execution", execution.text, json_text(costs.items[i], "stepExecutionId")) or_return
	}
	violations := read_json(store, s, `SELECT json_group_array(code) FROM (
		SELECT json_extract(payload_json,'$.code') || COALESCE(':' || json_extract(payload_json,'$.gateId'),'') code
		FROM work_evidence WHERE session_id='session' AND json_extract(payload_json,'$.kind')='guardViolation' ORDER BY rowid)`) or_return
	missing := read_json(store, s, `SELECT json_group_array(fact) FROM (
		SELECT json_extract(payload_json,'$.fact') fact FROM work_evidence
		WHERE session_id='session' AND json_extract(payload_json,'$.kind')='guardEvidenceUnavailable' ORDER BY rowid)`) or_return
	v, v_err := make([]string, len(violations.items), a)
	m, m_err := make([]string, len(missing.items), a)
	if v_err != nil || m_err != nil {return {}, fail(s, "durable.policy", "allocated evidence", [2]mem.Allocator_Error{v_err, m_err})}
	for item, i in violations.items {
		if item.kind != .String {return {}, fail(s, "durable.violation", "string code", item)}
		v[i] = item.text
	}
	for item, i in missing.items {
		if item.kind != .String {return {}, fail(s, "durable.missing", "string fact", item)}
		m[i] = item.text
	}
	out.violations, out.missing = v, m
	control := read_json(store, s, `SELECT json_array(
		(SELECT count(*) FROM work_evidence WHERE session_id='session' AND json_extract(payload_json,'$.kind')='sessionOutcome'),
		(SELECT count(*) FROM work_attempts WHERE session_id='session' AND state='reconciled' AND superseded_by_fence=(SELECT fence FROM work_tasks WHERE id='t')),
		(SELECT count(*) FROM work_leases WHERE session_id='session' AND state='active'),
		(SELECT count(*) FROM workflow_session_claims WHERE session_id='session' AND phase='active'),
		(SELECT count(*) FROM work_leases WHERE session_id='session' AND state='released' AND credential_digest IS NULL),
		(SELECT count(*) FROM workflow_session_claims WHERE session_id='session' AND phase='released'),
		(SELECT count(*) FROM work_evidence WHERE session_id='session' AND json_extract(payload_json,'$.registration')='settled'),
		(SELECT count(*) FROM work_decisions WHERE session_id='session' AND json_extract(payload_json,'$.kind.kind')='stop'))`) or_return
	if len(control.items) != 8 {return {}, fail(s, "durable.close", "eight counts", control)}
	for name, i in ([7]string{"outcome", "reconciled", "active_lease", "active_claim", "released_lease", "released_claim", "settled_registration"}) {
		expected := "0" if i == 2 || i == 3 else "1"
		same(s, fmt.tprintf("durable.%s.count", name), expected, control.items[i].text) or_return
	}
	stop_count := tc.counter_of(control.items[7]) or_return
	if stop_count > 1 {return {}, fail(s, "durable.stop.count", "0 or 1", stop_count)}
	out.stop = stop_count == 1
	// Reassess the persisted outcome as one historical row, including all
	// repeated gate results in their saved order.
	prior := [1]tc.Prior_Attempt{{id = w.owner.attempt, session = w.owner.session, payload = payload}}
	stored_task := read_json(store, s, "SELECT payload_json FROM work_tasks WHERE id=?1", w.owner.task) or_return
	facts := tc.Acceptance_Input{task_id = w.owner.task, task = stored_task, prior = prior[:], prior_count = {true, 1}}
	convergence_counts(s, facts, .Candidate, len(w.rows), &out, a) or_return
	return out, true
}

@(private)
apply_write :: proc(w: ^Replay, s: Site, rollback: bool) -> bool {
	a, phase, db := w.store.allocator, w.fixture.mode, w.store.path
	before := read_durable_rows(w.store, s) or_return
	applied := false
	#partial switch phase {
	case .Candidate:
		req := request(w.store, s, w.durable.version) or_return
		gate: local.Run_Commit_Gate
		expected := ""
		reached_gate := false
		if rollback {
			// Veto after the writer inserts admission rows, before COMMIT.
			gate = {data = &reached_gate, enter = proc(data: rawptr) -> bool {
				// lifetime: run_admit_registered invokes the gate synchronously.
				(cast(^bool)data)^ = true
				return false
			}}
			expected = "task run host is closed"
		}
		if w.result.refusal != "" {
			for r in tc.Run_Refusal {
				if refusal_name(r) == w.result.refusal {expected = tc.run_refusal_message(r); break}
			}
		}
		owner, message, disposition := local.run_admit_registered(db, req, NOW, gate, a)
		same(s, "admission.error", expected, message) or_return
		same(s, "admission.commit_gate", rollback && w.result.refusal == "", reached_gate) or_return
		if message != "" {
			same(s, "admission.disposition", tc.Admission_Disposition.Rolled_Back, disposition) or_return
			same(s, "admission.ticket", u64(0), owner.ticket) or_return
		} else {
			same(s, "admission.disposition", tc.Admission_Disposition.Committed, disposition) or_return
			w.owner, applied = owner, true
		}
	case .Report:
		if rollback {
			exec_sql(w.store, s, `CREATE TRIGGER fixture_abort BEFORE INSERT ON work_evidence
				WHEN json_extract(NEW.payload_json,'$.kind')='sessionOutcome'
				BEGIN SELECT RAISE(ABORT,'history fixture rollback'); END`) or_return
		}
		receipt, error, refusal := settle(w)
		if rollback {
			exec_sql(w.store, s, "DROP TRIGGER fixture_abort") or_return
			same(s, "rollback.report.error", "work store error: history fixture rollback", error) or_return
			same(s, "rollback.report.refusal", tc.Run_Refusal.None, refusal) or_return
			same(s, "rollback.report.receipt", local.Run_Receipt{}, receipt) or_return
		} else {
			same(s, "report.error", "", error) or_return
			same(s, "report.refusal", tc.Run_Refusal.None, refusal) or_return
			same(s, "report.receipt.state", w.result.state, receipt.task_state) or_return
			check_receipt(s, w.owner, receipt) or_return
			applied = true
		}
	case .Human:
		// The model's Human operation assesses authority. It does not submit
		// a granted Accept. Exercise the actual command for a refusal.
		if w.result.refusal != "" {
			message := local.decide_task(db, {task = "t", principal = "fixture", decision_id = "accept",
				expected = u64(w.durable.version), choice = .Accept}, NOW, a)
			same(s, "human.accept.error", tc.refusal_message(.Completion_Unmet), message) or_return
		}
	case: return fail(s, "write.phase", "native writer phase", phase)
	}
	after := read_durable_rows(w.store, s) or_return
	task := read_task(w.store, s) or_return
	if applied {
		if phase == .Candidate {
			facts := facts_from_store(w, s, .Candidate) or_return
			out := Output{state = task.phase}
			convergence_counts(s, facts, .Candidate, len(w.rows), &out, a) or_return
			task.output = out
			ownership := read_json(w.store, s, `SELECT json_array(
				(SELECT count(*) FROM work_attempts WHERE session_id='session' AND state='running' AND generation=CAST(?1 AS INTEGER)),
				(SELECT count(*) FROM work_leases WHERE session_id='session' AND state='active' AND fence=(SELECT fence FROM work_tasks WHERE id='t')),
				(SELECT count(*) FROM workflow_session_claims WHERE session_id='session' AND phase='active'),
				(SELECT count(*) FROM work_evidence WHERE session_id='session' AND json_extract(payload_json,'$.kind')='sessionOutcome'))`,
				fmt.tprintf("%d", w.owner.generation)) or_return
			if len(ownership.items) != 4 {return fail(s, "durable.admission", "four counts", ownership)}
			for name, i in ([4]string{"attempt", "lease", "claim", "outcome"}) {
				same(s, fmt.tprintf("durable.%s.count", name), "0" if i == 3 else "1", ownership.items[i].text) or_return
			}
		} else {
			task.output = report_projection(w, s, task) or_return
		}
		w.durable = task
	} else {
		unchanged(s, before, after) or_return
	}
	w.closed_rows = after
	w.phase = "first_running" if applied && w.name == "first" && phase == .Candidate else "terminal"
	return true
}

@(private)
advance :: proc(w: ^Replay, s: Site, input: Input) -> bool {
	switch input.op {
	case "select":
		if w.phase == "init" {return select_fixture(w, s, input.fixture)}
	case "append":
		if w.phase == "append" {return append_row(w, s, input.row)}
	case "assess":
		if w.phase == "append" {
			observe_result(w, s, w.fixture.mode) or_return
			w.phase = "assessed"
			return true
		}
	case "commit", "rollback":
		if w.phase == "assessed" || (w.phase == "report_assessed" && input.op == "commit") {
			return apply_write(w, s, input.op == "rollback")
		}
	case "report":
		if w.phase == "first_running" {
			a := w.store.allocator
			same(s, "delivery.error", "", local.run_deliver(w.store.path, w.owner,
				w.owner.credential, w.owner.launch_token, NOW, a)) or_return
			same(s, "session.running", "", local.run_record(w.store.path, w.owner,
				{session = w.owner.session, status = .Running}, NOW, a)) or_return
			mark_stopped(w, s) or_return
			w.fixture.mode = .Report
			observe_result(w, s, .Report) or_return
			w.phase = "report_assessed"
			return true
		}
	case "scalar":
		if w.phase == "init" || w.phase == "scalar" {
			w.result = scalar(s, input, w.store.allocator) or_return
			if w.phase == "init" {w.closed_rows = read_durable_rows(w.store, s) or_return}
			w.phase = "scalar"
			return true
		}
	case "reopen":
		if w.phase == "terminal" || w.phase == "scalar" {
			actual := read_durable_rows(w.store, s) or_return
			return unchanged(s, w.closed_rows, actual)
		}
	}
	return fail(s, "input.op", fmt.tprintf("operation valid in %s", w.phase), input.op)
}

@(private)
init_replay :: proc(w: ^Replay, s: Site, allocator: mem.Allocator) -> bool {
	init_store(&w.store, s, allocator) or_return
	w.durable = read_task(w.store, s) or_return
	w.baseline = w.durable
	rows, allocation := make([dynamic]Judgment, 0, 3, allocator)
	if allocation != nil {return fail(s, "rows", "allocated input ledger", allocation)}
	w.rows, w.phase = rows, "init"
	return true
}

// check_trace borrows the decoded trace. The caller owns the Trace, while this
// invocation owns its private SQLite file and the arena for native projections.
check_trace :: proc(path: string, trace: ^q.Trace, allocator: mem.Allocator) -> bool {
	s := Site{path = path}
	if trace == nil || len(trace.states) == 0 {return fail(s, "states", "nonempty trace", "absent")}
	if meta, present := trace.meta.?; present {s.seed, _ = q.record_get(meta, "seed")}
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, allocator, allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	w: Replay
	defer if w.store.dir != "" {
		_ = same(s, "sqlite.directory.cleanup", os.Error(nil), os.remove_all(w.store.dir))
	}
	init_replay(&w, s, a) or_return
	for row, i in trace.states {
		s.row = i
		r := record(s, "state", row, 7) or_return
		input := input_of(s, r) or_return
		if i == 0 {
			same(s, "input.op", "init", input.op) or_return
		} else {
			advance(&w, s, input) or_return
		}
		name := field_of(s, r, "fixture", string) or_return
		phase := field_of(s, r, "phase", string) or_return
		out := field_of(s, r, "result", q.Record) or_return
		same(s, "fixture", name, w.name) or_return
		same(s, "phase", phase, w.phase) or_return
		compare_rows(s, r, "rows", w.rows[:]) or_return
		compare_output(s, out, "result", w.result) or_return
		compare_snapshot(s, r, "baseline", w.baseline) or_return
		task := read_task(w.store, s) or_return
		task.output = w.durable.output
		compare_snapshot(s, r, "durable", task) or_return
	}
	cleanup := os.remove_all(w.store.dir)
	w.store.dir = ""
	return same(s, "sqlite.directory.cleanup", os.Error(nil), cleanup)
}
