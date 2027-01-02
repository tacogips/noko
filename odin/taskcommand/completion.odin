package taskcommand

// Completion and guard evidence of `decide --accept`, following the historical
// terminal policy, completion and guard rules. The caller reads every input
// inside one transaction. Any missing or unreadable fact refuses.

import "core:mem"
import "core:slice"
import "core:strings"

// One stored session. loaded is false when it is missing or fails verification.
Session_Facts :: struct {
	loaded:       bool,
	status:       string,
	failure_kind: string,
	timed:        bool, // duration_ms is known
	duration_ms:  u64,
	executions:   []Json,
}

// One earlier attempt row of the same task.
Prior_Attempt :: struct {
	id, session, payload: string,
	stored:               Session_Facts,
}

Row_Text :: struct {
	id, payload: string,
}

Acceptance_Input :: struct {
	task_id:   string,
	task:      Json, // decoded with Record_Type.Task
	outcome:   Json, // the outcome member of the latest attempt payload
	evidence:  []string, // gate and verification rows in insertion order
	findings:  []Row_Text,
	decisions: []Row_Text,
	prior:     []Prior_Attempt, // by generation then attempt id
	current:   Session_Facts,
	prior_count: Count_Fact,
	live: Live_Policy_Facts,
	retained: []Guard_Violation,
	runner_starts: []Runner_Start_Binding,
	fresh_projection: bool,
}

@(private)
Gate :: struct {
	gate, step, execution, decision: string,
	findings:                        string, // identity set of the blocking findings
	blocking:                        int,
	unavailable:                     bool, // blocking finding identities are unknown
	has_met, met:                    bool,
	result:                          Json,
}

@(private)
Finding :: struct {
	gate:     string,
	blocking: bool,
}

@(private)
Ledger :: struct {
	gates:        [dynamic]Gate,
	history_ok:   bool,
	verification: map[string]bool,
	verification_ok: bool,
	findings:     [dynamic]Finding,
}

@(private)
text_of :: proc(value: Json, key: string) -> string {
	text, _ := json_string(value, key)
	return text
}

@(private)
member :: proc(value: Json, key: string) -> Json {
	item, _ := json_get(value, key)
	return item
}

@(private)
number_of :: proc(value: Json, key: string) -> (u64, bool) {
	item, found := json_get(value, key)
	if !found || item.kind != .Number || len(item.text) == 0 ||
	   item.text[0] < '0' || item.text[0] > '9' ||
	   (len(item.text) > 1 && item.text[0] == '0') {return 0, false}
	return version_of(item.text)
}

@(private)
identities :: proc(findings: Json, allocator: mem.Allocator) -> (string, bool) {
	rows, err := make([]string, len(findings.items), allocator)
	if err != nil {return "", false}
	for finding, i in findings.items {
		keys := []Json{member(finding, "id"), member(finding, "filePath"), member(finding, "message")}
		rows[i] = json_text({kind = .Array, items = keys}, false, allocator)
		if rows[i] == "" {return "", false}
	}
	slice.sort(rows)
	used := 0
	for row in rows {
		if used == 0 || rows[used - 1] != row {
			rows[used] = row
			used += 1
		}
	}
	text, join_error := strings.join(rows[:used], "\n", allocator)
	return text, join_error == nil
}

BLOCKING_IDENTITIES_NOTE :: "blocking finding identities unavailable"

@(private)
full_gate :: proc(typed: Json, allocator: mem.Allocator) -> (out: Gate, ok: bool) {
	findings := member(typed, "blockingFindings")
	ids := identities(findings, allocator) or_return
	gate := Gate{
		gate = text_of(typed, "gateId"),
		step = text_of(typed, "stepId"),
		execution = text_of(typed, "stepExecutionId"),
		decision = text_of(typed, "decision"),
		findings = ids,
		blocking = len(findings.items),
		result = typed,
	}
	for note in member(typed, "diagnostics").items {
		gate.unavailable ||= note.text == BLOCKING_IDENTITIES_NOTE
	}
	if gate.gate == "" || gate.step == "" || gate.execution == "" {return {}, false}
	if gate.unavailable && gate.decision != "rejected" && gate.decision != "needs_work" {return {}, false}
	return gate, true
}

@(private)
expand_compact_gate :: proc(typed: Json, unavailable: bool, allocator: mem.Allocator) -> (out: Json, ok: bool) {
	expanded := json_parse(`{"gateId":"","stepId":"","stepExecutionId":"","decision":"","severityCounts":{"high":0,"medium":0,"low":0,"informational":0},"blockingFindings":[],"evidenceRefs":[],"residualRisks":[],"diagnostics":[]}`, allocator) or_return
	for key, i in expanded.keys {
		if item, present := json_get(typed, key); present {expanded.items[i] = item}
		if key == "diagnostics" && unavailable {
			notes, err := make([]Json, 1, allocator)
			if err != nil {return {}, false}
			notes[0] = {kind = .String, text = BLOCKING_IDENTITIES_NOTE}
			expanded.items[i].items = notes
		}
	}
	return expanded, true
}

// A full gate record or the compact one.
@(private)
decode_gate :: proc(value: Json, allocator: mem.Allocator) -> (gate: Gate, ok: bool) {
	_, detailed := json_get(value, "blockingFindings")
	if !detailed {_, detailed = json_get(value, "severityCounts")}
	if detailed {
		typed := decode_record(value, .Gate_Result, allocator) or_return
		gate = full_gate(typed, allocator) or_return
		if _, declared := json_get(value, "blockingFindingCount"); declared {
			count := number_of(value, "blockingFindingCount") or_return
			if count != u64(gate.blocking) {return {}, false}
		}
	} else {
		typed := decode_record(value, .Compact_Gate, allocator) or_return
		count := number_of(typed, "blockingFindingCount") or_return
		full := expand_compact_gate(typed, count != 0, allocator) or_return
		gate = full_gate(full, allocator) or_return
	}
	if acceptance, found := json_get(value, "acceptance"); found {
		met := json_get(acceptance, "met") or_return
		if met.kind != .Bool {return}
		gate.has_met, gate.met = true, met.boolean
	}
	return gate, true
}

@(private)
declared_step_ok :: proc(task: Json, gate: Gate) -> bool {
	for declared in member(member(task, "completion"), "gates").items {
		if text_of(declared, "id") == gate.gate && text_of(declared, "stepId") != gate.step {return false}
	}
	return true
}

@(private)
recorded :: proc(input: ^Acceptance_Input, allocator: mem.Allocator) -> (Ledger, bool) {
	gates, gate_error := make([dynamic]Gate, allocator)
	verification, verification_error := make(map[string]bool, 8, allocator)
	findings, finding_error := make([dynamic]Finding, allocator)
	if gate_error != nil || verification_error != nil || finding_error != nil {return {}, false}
	ledger := Ledger{
		gates = gates,
		history_ok = true,
		verification = verification,
		verification_ok = true,
		findings = findings,
	}
	for row in input.evidence {
		envelope, parsed := json_parse(row, allocator)
		if !parsed {return {}, false}
		payload, found := json_get(envelope, "payload")
		if !found {
			reference := member(envelope, "payloadRef")
			if text_of(reference, "kind") == "inline" {payload, found = json_get(reference, "inline")}
		}
		switch text_of(envelope, "kind") {
		case "verification":
			if name, named := json_string(payload, "id"); named && name != "" {
				if _, err := map_insert(&ledger.verification, name, text_of(payload, "outcome") == "passed"); err != nil {return {}, false}
			} else {
				ledger.verification_ok = false
			}
		case "gate":
			gate, sound := decode_gate(payload, allocator)
			if found && sound && declared_step_ok(input.task, gate) {
				if count, err := append(&ledger.gates, gate); err != nil || count != 1 {return {}, false}
			} else {
				ledger.history_ok = false
			}
		}
	}
	for row in input.findings {
		value, parsed := json_parse(row.payload, allocator)
		if !parsed {return {}, false}
		severity, sev_error := strings.to_lower(text_of(value, "severity"), allocator)
		status, status_error := strings.to_lower(text_of(value, "status"), allocator)
		if sev_error != nil || status_error != nil {return {}, false}
		serious := severity != "low" && severity != "informational" && severity != "medium"
		open := status != "resolved" && status != "dismissed"
		finding := Finding{gate = text_of(value, "gateId"), blocking = serious && open}
		if count, err := append(&ledger.findings, finding); err != nil || count != 1 {return {}, false}
	}
	// A corrupt or unsupported gate row cannot uncover an older pass.
	if !ledger.history_ok {clear(&ledger.gates)}
	return ledger, true
}

// The result borrows the ledger's arena. Select by id before checking identity or decision.
@(private)
latest_record :: proc(ledger: ^Ledger, id: string) -> (Gate, bool) {
	#reverse for gate in ledger.gates {
		if gate.gate == id {return gate, true}
	}
	return {}, false
}

// Every required gate must have a judged accepted output of its latest
// completed execution.
@(private)
acceptance_met :: proc(input: ^Acceptance_Input, ledger: ^Ledger, fresh: bool) -> bool {
	if !ledger.history_ok || !input.current.loaded {return false}
	required := 0
	for declared in member(member(input.task, "completion"), "gates").items {
		if !member(declared, "required").boolean {continue}
		required += 1
		id, step := text_of(declared, "id"), text_of(declared, "stepId")
		latest, found := latest_execution(input.current, step, !fresh)
		if !found {return false}
		judged, recorded_gate := latest_record(ledger, id)
		if !recorded_gate || judged.step != step || text_of(latest, "executionId") != judged.execution {return false}
		output := member(latest, "acceptedOutput")
		if payload, wrapped := json_get(output, "payload"); wrapped {output = payload}
		verdict := member(member(member(output, "loopGate"), "acceptance"), "met")
		if verdict.kind != .Bool || !verdict.boolean || (judged.has_met && !judged.met) {return false}
	}
	return required > 0
}

// The latest completed execution of a step, in the stored execution order.
@(private)
latest_execution :: proc(current: Session_Facts, step: string, needs_output: bool) -> (Json, bool) {
	#reverse for execution in current.executions {
		if text_of(execution, "stepId") != step || text_of(execution, "status") != "completed" {continue}
		if needs_output && member(execution, "acceptedOutput").kind == .Null {continue}
		return execution, true
	}
	return {}, false
}

// Fresh reports bind each recorded visit to exactly one verified root execution.
@(private)
bound_gates :: proc(input: ^Acceptance_Input, ledger: ^Ledger, allocator: mem.Allocator) -> bool {
	if !input.current.loaded {return false}
	steps, err := make(map[string]string, len(input.current.executions), allocator)
	if err != nil {return false}
	for execution in input.current.executions {
		id, step := text_of(execution, "executionId"), text_of(execution, "stepId")
		if id == "" || step == "" || id in steps {return false}
		if _, fault := map_insert(&steps, id, step); fault != nil {return false}
	}
	for gate in ledger.gates {
		if steps[gate.execution] != gate.step {return false}
	}
	return true
}

@(private)
completion_met :: proc(input: ^Acceptance_Input, ledger: ^Ledger, phase: Policy_Phase, allocator: mem.Allocator) -> (out: Completion_Facts, ok: bool) {
	fresh := phase == .Report || input.fresh_projection
	facts := Completion_Facts{
		completed = text_of(input.outcome, "sessionStatus") == "completed",
		gates_clear = true,
		verifications_clear = true,
		findings_clear = true,
		criteria_clear = true,
	}
	contract := member(input.task, "completion")
	facts.human_required = member(contract, "requiresHumanAccept").boolean
	results, raw: Json
	if phase != .Report {
		if stored, found := json_get(input.outcome, "gateResults"); found {
			typed := decode_record(stored, .Gate_Results, allocator) or_return
			results, raw = typed, stored
		}
	}
	for declared in member(contract, "gates").items {
		if !member(declared, "required").boolean {continue}
		id, step := text_of(declared, "id"), text_of(declared, "stepId")
		judgment, has_judgment := latest_record(ledger, id)
		if !ledger.history_ok || id == "" || step == "" {facts.gates_clear = false; continue}
		if fresh {
			execution, found := latest_execution(input.current, step, false)
			facts.gates_clear &&= found && has_judgment && text_of(execution, "executionId") == judgment.execution
		}
		if phase == .Report {
			facts.gates_clear &&= has_judgment && gate_passed(judgment, step)
			continue
		}
		latest := -1
		#reverse for result, i in results.items {
			if text_of(result, "gateId") == id {latest = i; break}
		}
		if latest < 0 {facts.gates_clear = false; continue}
		result, read := full_gate(results.items[latest], allocator)
		facts.gates_clear &&= read && gate_passed(result, step)
		if _, declared_count := json_get(raw.items[latest], "blockingFindingCount"); declared_count {
			count, valid := number_of(raw.items[latest], "blockingFindingCount")
			facts.gates_clear &&= valid && count == 0
		}
		if has_judgment {
			facts.gates_clear &&= judgment.execution == result.execution && gate_passed(judgment, step)
		}
	}
	for required in member(contract, "verification").items {
		facts.verifications_clear &&= (!fresh || ledger.verification_ok) && ledger.verification[text_of(required, "name")]
	}
	for finding in ledger.findings {facts.findings_clear &&= !finding.blocking}
	facts.criteria_clear = len(member(contract, "acceptance").items) == 0 || acceptance_met(input, ledger, fresh)
	return facts, true
}

@(private)
gate_passed :: proc(gate: Gate, step: string) -> bool {
	return gate.step == step && gate.execution != "" && gate.decision == "accepted" &&
		gate.blocking == 0 && !gate.unavailable
}

@(private)
saturating :: proc(a, b: u64) -> u64 {
	return max(u64) if a > max(u64) - b else a + b
}

@(private)
input_settled :: proc(session: Session_Facts) -> bool {
	switch session.status {
	case "completed", "failed", "cancelled", "suspended": return session.loaded
	}
	return false
}

// Whether the human decision needs verified current and predecessor snapshots.
// Convergence and attempt counts use predecessor rows even without snapshots.
acceptance_needs :: proc(task: Json) -> (current, prior: bool) {
	guard := member(task, "guard")
	budget, budgeted := json_get(guard, "budget")
	_, converging := json_get(guard, "convergence")
	_, watched := json_get(guard, "inactivity")
	_, tokens := number_of(budget, "maxTotalTokens")
	_, wall := number_of(budget, "maxWallClockMs")
	current = budgeted || converging || watched || len(member(member(task, "completion"), "acceptance").items) > 0
	return current, tokens || wall
}

// allocator should be an arena. Existing callers supply the whole prior list.
acceptance_clear :: proc(input: Acceptance_Input, allocator := context.allocator) -> bool {
	facts := input
	if !facts.prior_count.known {facts.prior_count = {known = true, value = u64(len(input.prior))}}
	assessment := assess_run(facts, .Human, allocator)
	return guards_clear(assessment) && completion_clear(assessment.completion)
}
