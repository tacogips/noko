package taskcommand

// Completion and guard evidence of `decide --accept`, following the historical
// terminal policy, completion and guard rules. The caller reads every input
// inside one transaction. Any missing or unreadable fact refuses.

import "core:mem"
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
}

@(private = "file")
Gate :: struct {
	gate, step, execution, decision: string,
	findings:                        string, // identity set of the blocking findings
	blocking:                        int,
	unavailable:                     bool, // blocking finding identities are unknown
	has_met, met:                    bool,
}

@(private = "file")
Finding :: struct {
	gate:     string,
	blocking: bool,
}

@(private = "file")
Ledger :: struct {
	gates:        [dynamic]Gate,
	history_ok:   bool,
	verification: map[string]bool,
	findings:     [dynamic]Finding,
}

@(private = "file")
text_of :: proc(value: Json, key: string) -> string {
	text, _ := json_string(value, key)
	return text
}

@(private = "file")
member :: proc(value: Json, key: string) -> Json {
	item, _ := json_get(value, key)
	return item
}

@(private = "file")
number_of :: proc(value: Json, key: string) -> (u64, bool) {
	item, found := json_get(value, key)
	if !found || item.kind != .Number {return 0, false}
	return version_of(item.text)
}

@(private = "file")
identities :: proc(findings: Json, allocator: mem.Allocator) -> string {
	rows := make([dynamic]string, allocator)
	for finding in findings.items {
		keys := []Json{member(finding, "id"), member(finding, "filePath"), member(finding, "message")}
		row := json_text({kind = .Array, items = keys}, false, allocator)
		at := 0
		for at < len(rows) && rows[at] < row {at += 1}
		if at == len(rows) || rows[at] != row {inject_at(&rows, at, row)}
	}
	return strings.join(rows[:], "\n", allocator)
}

@(private = "file")
full_gate :: proc(typed: Json, allocator: mem.Allocator) -> Gate {
	findings := member(typed, "blockingFindings")
	gate := Gate{
		gate = text_of(typed, "gateId"),
		step = text_of(typed, "stepId"),
		execution = text_of(typed, "stepExecutionId"),
		decision = text_of(typed, "decision"),
		findings = identities(findings, allocator),
		blocking = len(findings.items),
	}
	for note in member(typed, "diagnostics").items {
		gate.unavailable ||= note.text == "blocking finding identities unavailable"
	}
	return gate
}

// A full gate record or the compact one.
@(private = "file")
decode_gate :: proc(value: Json, allocator: mem.Allocator) -> (gate: Gate, ok: bool) {
	_, detailed := json_get(value, "blockingFindings")
	if !detailed {_, detailed = json_get(value, "severityCounts")}
	if detailed {
		typed := decode_record(value, .Gate_Result, allocator) or_return
		gate = full_gate(typed, allocator)
		if _, declared := json_get(value, "blockingFindingCount"); declared {
			count := number_of(value, "blockingFindingCount") or_return
			if count != u64(gate.blocking) {return}
		}
	} else {
		typed := decode_record(value, .Compact_Gate, allocator) or_return
		gate = {
			gate = text_of(typed, "gateId"),
			step = text_of(typed, "stepId"),
			execution = text_of(typed, "stepExecutionId"),
			decision = text_of(typed, "decision"),
		}
		count := number_of(typed, "blockingFindingCount") or_return
		gate.unavailable = count != 0
		if gate.unavailable && gate.decision != "rejected" && gate.decision != "needs_work" {return}
	}
	if gate.gate == "" || gate.step == "" || gate.execution == "" {return}
	if acceptance, found := json_get(value, "acceptance"); found {
		met := json_get(acceptance, "met") or_return
		if met.kind != .Bool {return}
		gate.has_met, gate.met = true, met.boolean
	}
	return gate, true
}

@(private = "file")
declared_step_ok :: proc(task: Json, gate: Gate) -> bool {
	for declared in member(member(task, "completion"), "gates").items {
		if text_of(declared, "id") == gate.gate && text_of(declared, "stepId") != gate.step {return false}
	}
	return true
}

@(private = "file")
recorded :: proc(input: ^Acceptance_Input, allocator: mem.Allocator) -> (Ledger, bool) {
	gates, gate_error := make([dynamic]Gate, allocator)
	verification, verification_error := make(map[string]bool, 8, allocator)
	findings, finding_error := make([dynamic]Finding, allocator)
	if gate_error != nil || verification_error != nil || finding_error != nil {return {}, false}
	ledger := Ledger{
		gates = gates,
		history_ok = true,
		verification = verification,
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
			if name, named := json_string(payload, "id"); named {
				if _, err := map_insert(&ledger.verification, name, text_of(payload, "outcome") == "passed"); err != nil {return {}, false}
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
		severity := strings.to_lower(text_of(value, "severity"), allocator)
		status := strings.to_lower(text_of(value, "status"), allocator)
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
@(private = "file")
latest_record :: proc(ledger: ^Ledger, id: string) -> (Gate, bool) {
	#reverse for gate in ledger.gates {
		if gate.gate == id {return gate, true}
	}
	return {}, false
}

// Every required gate must have a judged accepted output of its latest
// completed execution.
@(private = "file")
acceptance_met :: proc(input: ^Acceptance_Input, ledger: ^Ledger, allocator: mem.Allocator) -> bool {
	if !ledger.history_ok || !input.current.loaded {return false}
	required := 0
	for declared in member(member(input.task, "completion"), "gates").items {
		if !member(declared, "required").boolean {continue}
		required += 1
		id, step := text_of(declared, "id"), text_of(declared, "stepId")
		latest: Json
		found := false
		#reverse for execution in input.current.executions {
			output, has := json_get(execution, "acceptedOutput")
			if text_of(execution, "stepId") == step && text_of(execution, "status") == "completed" && has && output.kind != .Null {
				latest, found = execution, true
				break
			}
		}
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

// Satisfied, or only the human acceptance that this decision gives is missing.
@(private = "file")
completion_met :: proc(input: ^Acceptance_Input, ledger: ^Ledger, allocator: mem.Allocator) -> bool {
	if text_of(input.outcome, "sessionStatus") != "completed" {return false}
	results, raw: Json
	if stored, found := json_get(input.outcome, "gateResults"); found {
		typed, ok := decode_record(stored, .Gate_Results, allocator)
		if !ok {return false}
		results, raw = typed, stored
	}
	contract := member(input.task, "completion")
	for declared in member(contract, "gates").items {
		if !member(declared, "required").boolean {continue}
		id, step := text_of(declared, "id"), text_of(declared, "stepId")
		if !ledger.history_ok || id == "" || step == "" {return false}
		latest := -1
		#reverse for result, i in results.items {
			if text_of(result, "gateId") == id {
				latest = i
				break
			}
		}
		if latest < 0 {return false}
		result := results.items[latest]
		execution := text_of(result, "stepExecutionId")
		if text_of(result, "stepId") != step || execution == "" ||
		   text_of(result, "decision") != "accepted" || len(member(result, "blockingFindings").items) != 0 {return false}
		if _, declared_count := json_get(raw.items[latest], "blockingFindingCount"); declared_count {
			count, valid := number_of(raw.items[latest], "blockingFindingCount")
			if !valid || count != 0 {return false}
		}
		if gate, found := latest_record(ledger, id); found {
			if gate.step != step || gate.execution != execution || gate.decision != "accepted" ||
			   gate.blocking != 0 || gate.unavailable {return false}
		}
	}
	for required in member(contract, "verification").items {
		passed, found := ledger.verification[text_of(required, "name")]
		if !found || !passed {return false}
	}
	// An open blocking finding refuses whether or not a required gate owns it.
	for finding in ledger.findings {
		if finding.blocking {return false}
	}
	return len(member(contract, "acceptance").items) == 0 || acceptance_met(input, ledger, allocator)
}

@(private = "file")
saturating :: proc(a, b: u64) -> u64 {
	return max(u64) if a > max(u64) - b else a + b
}

// Every execution's tokens counted once by execution id.
@(private = "file")
session_tokens :: proc(session: Session_Facts, allocator: mem.Allocator) -> (total: u64, ok: bool) {
	if !session.loaded {return}
	costs := make(map[string]u64, 8, allocator)
	for execution in session.executions {
		tokens := number_of(execution, "tokens") or_return
		costs[text_of(execution, "executionId")] = tokens
	}
	for _, cost in costs {total = saturating(total, cost)}
	return total, true
}

@(private = "file")
outcome_tokens :: proc(costs: Json, allocator: mem.Allocator) -> (total: u64, ok: bool) {
	seen := make(map[string]Json, 8, allocator)
	for cost in costs.items {
		seen[text_of(cost, "stepExecutionId")] = cost
	}
	for _, cost in seen {
		tokens := number_of(cost, "totalTokens") or_return
		total = saturating(total, tokens)
	}
	return total, true
}

// An absent limit is never reached.
@(private = "file")
limit_of_guard :: proc(section: Json, name: string) -> (u64, bool) {
	return number_of(section, name)
}

// False means at least one gate's blocking finding identities are unavailable.
@(private = "file")
rounds_of :: proc(gates: []Gate, visits, rounds: ^map[string]u64, allocator: mem.Allocator) -> bool {
	previous := make(map[string]string, 8, allocator)
	incomplete := make(map[string]bool, 8, allocator)
	for gate in gates {
		visits^[gate.gate] = saturating(visits^[gate.gate], 1)
		if gate.gate not_in rounds^ {rounds^[gate.gate] = 0}
		switch gate.decision {
		case "accepted":
			rounds^[gate.gate] = 0
			delete_key(&previous, gate.gate)
			delete_key(&incomplete, gate.gate)
		case "rejected", "needs_work":
			if gate.unavailable {
				incomplete[gate.gate] = true
				delete_key(&previous, gate.gate)
				rounds^[gate.gate] = 0
				continue
			}
			last, found := previous[gate.gate]
			rounds^[gate.gate] = saturating(rounds^[gate.gate], 1) if found && last == gate.findings else 1
			previous[gate.gate] = gate.findings
		}
	}
	return len(incomplete) == 0
}

// Whether every configured guard has its facts and none is violated.
@(private = "file")
guards_clear :: proc(input: ^Acceptance_Input, ledger: ^Ledger, allocator: mem.Allocator) -> bool {
	guard := member(input.task, "guard")
	budget, budgeted := json_get(guard, "budget")
	convergence, converging := json_get(guard, "convergence")
	_, watched := json_get(guard, "inactivity")
	if !budgeted && !converging && !watched {return true}
	if !input.current.loaded {return false}
	if watched {
		for execution in input.current.executions {
			if text_of(execution, "status") == "running" {return false}
		}
	}
	max_tokens, has_tokens := limit_of_guard(budget, "maxTotalTokens")
	max_wall, has_wall := limit_of_guard(budget, "maxWallClockMs")
	max_proposals, has_proposals := limit_of_guard(budget, "maxProposals")
	max_attempts, has_attempts := limit_of_guard(budget, "maxAttempts")
	max_visits, has_visits := limit_of_guard(convergence, "maxGateVisits")
	max_rounds, has_rounds := limit_of_guard(convergence, "maxRepeatedFindingRounds")
	wants_convergence := has_visits || has_rounds

	attempts := u64(1)
	tokens, wall := u64(0), u64(0)
	history, history_error := make([dynamic]Gate, allocator)
	if history_error != nil {return false}
	complete := ledger.history_ok
	for row in input.prior {
		attempts = saturating(attempts, 1)
		outcome: Json
		found := false
		if stored, ok := json_parse(row.payload, allocator); ok &&
		   text_of(stored, "id") == row.id && text_of(stored, "sessionId") == row.session && text_of(stored, "taskId") == input.task_id {
			outcome, found = json_get(stored, "outcome")
			found &&= outcome.kind == .Object
		}
		if wants_convergence {
			complete &&= found
			if results, has := json_get(outcome, "gateResults"); found && has {
				typed, ok := decode_record(results, .Gate_Results, allocator)
				complete &&= ok
				for result in typed.items {
					if count, err := append(&history, full_gate(result, allocator)); err != nil || count != 1 {return false}
				}
			}
		}
		settled := input_settled(row.stored)
		if has_wall {
			if !settled || !row.stored.timed {return false}
			wall = saturating(wall, row.stored.duration_ms)
		}
		if has_tokens {
			total: u64
			known: bool
			if costs := member(outcome, "costs"); found && len(costs.items) > 0 {
				total, known = outcome_tokens(costs, allocator)
			} else if settled {
				total, known = session_tokens(row.stored, allocator)
			}
			if !known {return false}
			tokens = saturating(tokens, total)
		}
	}
	if has_tokens {
		total, known := session_tokens(input.current, allocator)
		if !known {return false}
		if saturating(tokens, total) >= max_tokens {return false}
	}
	if has_wall {
		if !input.current.timed || saturating(wall, input.current.duration_ms) >= max_wall {return false}
	}
	if has_proposals {
		proposals := u64(0)
		for row in input.decisions {
			value, parsed := json_parse(row.payload, allocator)
			if !parsed {return false}
			typed, ok := decode_record(value, .Decision, allocator)
			if !ok || text_of(typed, "id") != row.id || text_of(typed, "task_id") != input.task_id {return false}
			if text_of(member(typed, "kind"), "kind") == "proposeWorkflowChange" {proposals += 1}
		}
		if proposals >= max_proposals {return false}
	}
	if wants_convergence {
		if count, err := append(&history, ..ledger.gates[:]); err != nil || count != len(ledger.gates) {return false}
		if !complete || len(history) == 0 {return false}
		visits := make(map[string]u64, 8, allocator)
		rounds := make(map[string]u64, 8, allocator)
		identified := rounds_of(history[:], &visits, &rounds, allocator)
		if has_rounds && !identified {return false}
		for _, count in visits {
			if has_visits && count > max_visits {return false}
		}
		for _, count in rounds {
			if has_rounds && count >= max_rounds {return false}
		}
	}
	// The attempt budget binds only a retryable failure.
	if has_attempts && input.current.status == "failed" {
		rules := member(member(input.task, "director"), "deterministic")
		retryable := false
		switch input.current.failure_kind {
		case "adapterFailure", "promptTooLarge": retryable = member(rules, "rerunOnAdapterFailure").boolean
		case "nodeTimeout": retryable = member(rules, "rerunOnNodeTimeout").boolean
		}
		if retryable && attempts >= max_attempts {return false}
	}
	return true
}

@(private = "file")
input_settled :: proc(session: Session_Facts) -> bool {
	switch session.status {
	case "completed", "failed", "cancelled", "suspended": return session.loaded
	}
	return false
}

// Whether the guard or the declared acceptance needs the stored session of the
// latest attempt, and whether budgets need the earlier ones.
acceptance_needs :: proc(task: Json) -> (current, prior: bool) {
	guard := member(task, "guard")
	budget, budgeted := json_get(guard, "budget")
	_, converging := json_get(guard, "convergence")
	_, watched := json_get(guard, "inactivity")
	_, tokens := limit_of_guard(budget, "maxTotalTokens")
	_, wall := limit_of_guard(budget, "maxWallClockMs")
	current = budgeted || converging || watched || len(member(member(task, "completion"), "acceptance").items) > 0
	return current, tokens || wall
}

// allocator should be an arena.
acceptance_clear :: proc(input: Acceptance_Input, allocator := context.allocator) -> bool {
	facts := input
	ledger, readable := recorded(&facts, allocator)
	return readable && guards_clear(&facts, &ledger, allocator) && completion_met(&facts, &ledger, allocator)
}
