package taskcommand

import "core:mem"
import "core:slice"

// The zero values of both selectors are invalid.
Policy_Phase :: enum {Unset, Candidate, Live, Report, Human}
Policy_Validity :: enum {Invalid, Unsupported, Valid}
Gate_History :: enum {Unchecked, Sound, Corrupt}
Violation_Action :: enum {Fail, Warn, Ask_Director}

Policy_Limit :: struct {
	enabled: bool,
	limit: u64,
}

Run_Policy :: struct {
	max_attempts, max_tokens, max_wall_ms, max_proposals, max_visits, max_rounds: Policy_Limit,
	stall_ms, monitor_ms: u64,
	monitors_local, active: bool,
	action: Violation_Action,
}

// Unknown counts can still carry a verified lower bound.
Count_Fact :: struct {
	known: bool,
	value: u64,
}

Policy_Usage :: struct {
	tokens, wall_ms, proposals: Count_Fact,
}

Live_Policy_Facts :: struct {
	prior, current: Policy_Usage,
	idle_ms: Count_Fact,
}

Runner_Start_Binding :: struct {
	decision_id, task_id, attempt_id, session_id, row_session, created_at: string,
}

Guard_Code :: enum {
	Token_Budget, Wall_Clock_Budget, Proposal_Budget, Gate_Visits, Repeated_Findings, Inactivity, Attempt_Budget,
}
GUARD_CODE_NAMES := [Guard_Code]string {
	.Token_Budget = "tokenBudget", .Wall_Clock_Budget = "wallClockBudget", .Proposal_Budget = "proposalBudget",
	.Gate_Visits = "gateVisits", .Repeated_Findings = "repeatedFindings", .Inactivity = "inactivity",
	.Attempt_Budget = "attemptBudget",
}

Missing_Policy_Fact :: enum {
	Attempts, Convergence, Gate_Evidence, Inactivity, Proposals, Session, Tokens, Wall_Clock,
}
MISSING_POLICY_FACT_NAMES := [Missing_Policy_Fact]string {
	.Attempts = "attempts", .Convergence = "convergence", .Gate_Evidence = "gateEvidence",
	.Inactivity = "inactivity", .Proposals = "proposals", .Session = "session",
	.Tokens = "tokens", .Wall_Clock = "wallClock",
}

Guard_Violation :: struct {
	code: Guard_Code,
	gate_id: string,
}

Completion_Facts :: struct {
	completed, gates_clear, verifications_clear, findings_clear, criteria_clear, human_required: bool,
}

Policy_Assessment :: struct {
	validity: Policy_Validity,
	phase: Policy_Phase,
	report_status: Session_Status,
	policy: Run_Policy,
	prior: Policy_Usage,
	gate_history: Gate_History,
	gate_results: []Json,
	completion: Completion_Facts,
	violations: []Guard_Violation,
	missing: []Missing_Policy_Fact,
	hard_limit: bool,
}

completion_clear :: proc(facts: Completion_Facts) -> bool {
	return facts.completed && facts.gates_clear && facts.verifications_clear &&
		facts.findings_clear && facts.criteria_clear
}

guards_clear :: proc(assessment: Policy_Assessment) -> bool {
	return assessment.validity == .Valid && len(assessment.violations) == 0 && len(assessment.missing) == 0
}

@(private = "file")
policy_fields :: proc(value: Json, names: ..string) -> bool {
	if value.kind != .Object || len(value.keys) != len(value.items) {return false}
	for key, i in value.keys {
		found := false
		for name in names {found ||= key == name}
		if !found {return false}
		for prior in value.keys[:i] {
			if prior == key {return false}
		}
	}
	return true
}

@(private = "file")
policy_limit :: proc(section: Json, field: string) -> (out: Policy_Limit, ok: bool) {
	if member(section, field).kind == .Null {return {}, true}
	n := number_of(section, field) or_return
	return {enabled = true, limit = n}, true
}

// Parse limits on the strictly parsed source. Typed preview may omit unknown fields.
run_policy :: proc(task: Json) -> (out: Run_Policy, ok: bool) {
	if task.kind != .Object || len(task.keys) != len(task.items) {return {}, false}
	guard := member(task, "guard")
	if guard.kind == .Null {return {}, true}
	if !policy_fields(guard, "budget", "convergence", "inactivity", "onViolation", "lease", "handover") {return {}, false}
	policy: Run_Policy
	budget := member(guard, "budget")
	if budget.kind != .Null {
		if !policy_fields(budget, "maxAttempts", "maxTotalTokens", "maxWallClockMs", "maxProposals") {return {}, false}
		policy.max_attempts = policy_limit(budget, "maxAttempts") or_return
		policy.max_tokens = policy_limit(budget, "maxTotalTokens") or_return
		policy.max_wall_ms = policy_limit(budget, "maxWallClockMs") or_return
		policy.max_proposals = policy_limit(budget, "maxProposals") or_return
		if !policy.max_attempts.enabled && !policy.max_tokens.enabled &&
		   !policy.max_wall_ms.enabled && !policy.max_proposals.enabled {return {}, false}
		// Wall measurements use signed clock nanoseconds at both boundaries.
		if policy.max_wall_ms.limit > u64(max(i64) / NANOS_PER_MILLI) {return {}, false}
		policy.active = true
	}
	convergence := member(guard, "convergence")
	if convergence.kind != .Null {
		if !policy_fields(convergence, "maxGateVisits", "maxRepeatedFindingRounds") {return {}, false}
		policy.max_visits = policy_limit(convergence, "maxGateVisits") or_return
		policy.max_rounds = policy_limit(convergence, "maxRepeatedFindingRounds") or_return
		if !policy.max_visits.enabled && !policy.max_rounds.enabled {return {}, false}
		policy.active = true
	}
	inactivity := member(guard, "inactivity")
	if inactivity.kind != .Null {
		if !policy_fields(inactivity, "stallTimeoutMs", "monitorIntervalMs", "heartbeatBackends") {return {}, false}
		policy.stall_ms = number_of(inactivity, "stallTimeoutMs") or_return
		policy.monitor_ms = number_of(inactivity, "monitorIntervalMs") or_return
		if policy.monitor_ms == 0 || policy.monitor_ms > policy.stall_ms ||
		   policy.stall_ms > u64(max(i64) / NANOS_PER_MILLI) {return {}, false}
		backends := member(inactivity, "heartbeatBackends")
		if backends.kind != .Array {return {}, false}
		for backend in backends.items {
			if backend.kind != .String {return {}, false}
			// Only the in-process local backend is eligible. SDK runs never participate.
			policy.monitors_local ||= backend.text == "local"
		}
		policy.active = true
	}
	switch text_of(guard, "onViolation") {
	case "fail": policy.action = .Fail
	case "warn": policy.action = .Warn
	case "askDirector": policy.action = .Ask_Director
	case:
		if policy.active || member(guard, "onViolation").kind != .Null {return {}, false}
	}
	return policy, true
}

@(private = "file")
retryable_failure :: proc(input: ^Acceptance_Input) -> bool {
	if input.current.status != "failed" {return false}
	rules := member(member(input.task, "director"), "deterministic")
	switch input.current.failure_kind {
	case "adapterFailure", "promptTooLarge": return member(rules, "rerunOnAdapterFailure").boolean
	case "nodeTimeout": return member(rules, "rerunOnNodeTimeout").boolean
	}
	return false
}

@(private = "file")
metered_tokens :: proc(items: []Json, id_field, token_field: string, allocator: mem.Allocator) -> Count_Fact {
	costs, err := make(map[string]Count_Fact, 8, allocator)
	if err != nil {return {}}
	total := Count_Fact{known = true}
	for item in items {
		id := text_of(item, id_field)
		if id == "" {total.known = false; continue}
		n, known := number_of(item, token_field)
		if _, fault := map_insert(&costs, id, Count_Fact{known, n}); fault != nil {return {}}
	}
	for _, cost in costs {total = sum_measurements(total, cost)}
	return total
}

@(private = "file")
sum_measurements :: proc(a, b: Count_Fact) -> Count_Fact {
	return {known = a.known && b.known, value = saturating(a.value, b.value)}
}

@(private = "file")
runner_start :: proc(value: Json, row: Row_Text, input: ^Acceptance_Input) -> bool {
	if len(value.keys) != 6 || text_of(value, "id") != row.id || row.id == "" ||
	   text_of(value, "task_id") != input.task_id || input.task_id == "" ||
	   text_of(value, "producer") != "runner" || text_of(value, "created_at") == "" {return false}
	kind := member(value, "kind")
	if len(kind.keys) != 1 || text_of(kind, "kind") != "start" {return false}
	attempt := text_of(value, "attempt_id")
	if attempt == "" {return false}
	for binding in input.runner_starts {
		if binding.decision_id == row.id && binding.task_id == input.task_id &&
		   binding.attempt_id == attempt && binding.session_id != "" &&
		   binding.row_session == binding.session_id &&
		   binding.created_at == text_of(value, "created_at") {return true}
	}
	return false
}

@(private = "file")
proposal_count :: proc(input: ^Acceptance_Input, allocator: mem.Allocator) -> Count_Fact {
	total := Count_Fact{known = true}
	for row in input.decisions {
		value, parsed := json_parse(row.payload, allocator)
		if parsed && runner_start(value, row, input) {continue}
		typed, sound := decode_record(value, .Decision, allocator)
		if !parsed || !sound || text_of(typed, "id") != row.id || text_of(typed, "task_id") != input.task_id {
			total.known = false
			continue
		}
		if text_of(member(typed, "kind"), "kind") == "proposeWorkflowChange" {
			total.value = saturating(total.value, 1)
		}
	}
	return total
}

@(private = "file")
prior_outcome :: proc(row: Prior_Attempt, task_id: string, allocator: mem.Allocator) -> Json {
	value, parsed := json_parse(row.payload, allocator)
	if !parsed || row.id == "" || row.session == "" || task_id == "" ||
	   text_of(value, "id") != row.id || text_of(value, "sessionId") != row.session ||
	   text_of(value, "taskId") != task_id {return {}}
	outcome := member(value, "outcome")
	switch text_of(outcome, "sessionStatus") {
	case "completed", "failed", "cancelled", "suspended": return outcome
	}
	return {}
}

@(private = "file")
historical_gates :: proc(history: ^[dynamic]Gate, task, outcome: Json, allocator: mem.Allocator) -> bool {
	if outcome.kind != .Object {return false}
	results, present := json_get(outcome, "gateResults")
	if !present {return true}
	if results.kind != .Array {return false}
	for result in results.items {
		typed, valid := decode_record(result, .Gate_Result, allocator)
		if !valid {return false}
		gate, sound := full_gate(typed, allocator)
		if !sound || !declared_step_ok(task, gate) {return false}
		if _, has_count := json_get(result, "blockingFindingCount"); has_count {
			count, known := number_of(result, "blockingFindingCount")
			if !known || count != u64(gate.blocking) {return false}
		}
		if count, err := append(history, gate); count != 1 || err != nil {return false}
	}
	return true
}

Convergence_Counts :: struct {
	visits, rounds: u64,
	had_last, incomplete: bool,
}

Convergence_Decision :: struct {
	visits_exceeded, rounds_reached, missing_rounds: bool,
}

// Compare a single gate's accumulated counts. A zero visit count represents
// no gate observations. History-level availability is checked by fold_run.
compare_convergence :: proc(policy: Run_Policy, count: Convergence_Counts) -> Convergence_Decision {
	if count.visits == 0 {return {}}
	// Incomplete history can still contain a proven run of matching identities.
	// An observed gate with a known zero round count meets a zero threshold.
	return {
		visits_exceeded = policy.max_visits.enabled && count.visits > policy.max_visits.limit,
		rounds_reached = policy.max_rounds.enabled && (!count.incomplete || count.had_last) &&
			count.rounds >= policy.max_rounds.limit,
		missing_rounds = policy.max_rounds.enabled && count.incomplete,
	}
}

@(private = "file")
Gate_Counts :: struct {
	using count: Convergence_Counts,
	last: string,
}

@(private = "file")
rounds_of :: proc(gates: []Gate, allocator: mem.Allocator) -> (map[string]Gate_Counts, bool) {
	counts, err := make(map[string]Gate_Counts, 8, allocator)
	if err != nil {return {}, false}
	for gate in gates {
		state := counts[gate.gate]
		state.visits = saturating(state.visits, 1)
		switch gate.decision {
		case "accepted":
			state.rounds, state.had_last, state.incomplete = 0, false, false
		case "rejected", "needs_work":
			if gate.unavailable {
				state.rounds, state.had_last, state.incomplete = 0, false, true
			} else {
				state.rounds = saturating(state.rounds, 1) if state.had_last && state.last == gate.findings else 1
				state.last, state.had_last = gate.findings, true
			}
		}
		if _, fault := map_insert(&counts, gate.gate, state); fault != nil {return {}, false}
	}
	return counts, true
}

@(private = "file")
Guard_Fold :: struct {
	violations: [dynamic]Guard_Violation,
	missing: bit_set[Missing_Policy_Fact],
	hard_limit: bool,
}

@(private = "file")
hard_code :: proc(code: Guard_Code) -> bool {
	switch code {
	case .Token_Budget, .Wall_Clock_Budget, .Proposal_Budget, .Attempt_Budget: return true
	case .Gate_Visits, .Repeated_Findings, .Inactivity: return false
	}
	return false
}

@(private = "file")
violation :: proc(fold: ^Guard_Fold, code: Guard_Code, gate_id := "") -> bool {
	n, err := append(&fold.violations, Guard_Violation{code, gate_id})
	if n != 1 || err != nil {return false}
	fold.hard_limit ||= hard_code(code)
	return true
}

@(private = "file")
measure :: proc(fold: ^Guard_Fold, limit: Policy_Limit, count: Count_Fact, code: Guard_Code, fact: Missing_Policy_Fact) -> bool {
	if !limit.enabled {return true}
	if !count.known {fold.missing += {fact}}
	return count.value < limit.limit || violation(fold, code)
}

@(private = "file")
fold_convergence :: proc(fold: ^Guard_Fold, policy: Run_Policy, history: []Gate, allocator: mem.Allocator) -> bool {
	counts := rounds_of(history, allocator) or_return
	for gate, count in counts {
		decision := compare_convergence(policy, count.count)
		if decision.visits_exceeded {
			violation(fold, .Gate_Visits, gate) or_return
		}
		if decision.missing_rounds {fold.missing += {.Convergence}}
		if decision.rounds_reached {
			violation(fold, .Repeated_Findings, gate) or_return
		}
	}
	return true
}

@(private = "file")
fold_run :: proc(input: ^Acceptance_Input, ledger: ^Ledger, policy: Run_Policy, phase: Policy_Phase,
                 fold: ^Guard_Fold, allocator: mem.Allocator) -> (out: Policy_Usage, ok: bool) {
	prior: Policy_Usage
	current: Policy_Usage
	if phase == .Live {
		prior, current = input.live.prior, input.live.current
	} else {
		enough_history := input.prior_count.known && input.prior_count.value == u64(len(input.prior))
		prior.tokens.known, prior.wall_ms.known = enough_history, enough_history
		wants_convergence := policy.max_visits.enabled || policy.max_rounds.enabled
		converged := enough_history && ledger.history_ok
		history, history_error := make([dynamic]Gate, allocator)
		if history_error != nil {return {}, false}
		for row in input.prior {
			outcome: Json
			if wants_convergence || policy.max_tokens.enabled {outcome = prior_outcome(row, input.task_id, allocator)}
			if wants_convergence && !historical_gates(&history, input.task, outcome, allocator) {converged = false}
			settled := input_settled(row.stored)
			if policy.max_wall_ms.enabled {
				prior.wall_ms = sum_measurements(prior.wall_ms, {known = settled && row.stored.timed, value = row.stored.duration_ms if settled && row.stored.timed else 0})
			}
			if policy.max_tokens.enabled {
				tokens: Count_Fact
				if costs, found := json_get(outcome, "costs"); found && costs.kind != .Null && (costs.kind != .Array || len(costs.items) != 0) {
					if costs.kind == .Array {tokens = metered_tokens(costs.items, "stepExecutionId", "totalTokens", allocator)}
				} else if settled {
					tokens = metered_tokens(row.stored.executions, "executionId", "tokens", allocator)
				}
				prior.tokens = sum_measurements(prior.tokens, tokens)
			}
		}
		if wants_convergence && phase != .Candidate {
			if n, err := append(&history, ..ledger.gates[:]); n != len(ledger.gates) || err != nil {return {}, false}
		}
		if wants_convergence {
			if !converged || (len(history) == 0 && (phase != .Candidate || input.prior_count.value != 0)) {
				fold.missing += {.Convergence}
			} else {
				fold_convergence(fold, policy, history[:], allocator) or_return
			}
		}
		if policy.max_proposals.enabled {prior.proposals = proposal_count(input, allocator)}
		current = {tokens = {known = true}, wall_ms = {known = true}, proposals = {known = true}}
		if phase != .Candidate {
			if (policy.max_attempts.enabled || policy.max_wall_ms.enabled || policy.max_tokens.enabled ||
			    wants_convergence || policy.monitors_local) && !input.current.loaded {fold.missing += {.Session}}
			if policy.max_tokens.enabled {
				current.tokens = {}
				if input.current.loaded {
					current.tokens = metered_tokens(input.current.executions, "executionId", "tokens", allocator)
				}
			}
			if policy.max_wall_ms.enabled {
				current.wall_ms = {}
				if input.current.loaded && input.current.timed {current.wall_ms = {true, input.current.duration_ms}}
			}
			// Historical human acceptance required a settled snapshot for any
			// configured inactivity rule, even for an unmonitored backend.
			if policy.monitors_local || (phase == .Human && !input.fresh_projection && policy.monitor_ms != 0) {
				if !input.current.loaded {fold.missing += {.Inactivity}}
				for execution in input.current.executions {
					if text_of(execution, "status") == "running" {fold.missing += {.Inactivity}}
				}
			}
		}
		attempts := input.prior_count
		if phase == .Candidate || retryable_failure(input) {
			if phase != .Candidate {attempts.value = saturating(attempts.value, 1)}
			measure(fold, policy.max_attempts, attempts, .Attempt_Budget, .Attempts) or_return
		}
	}
	measure(fold, policy.max_tokens, sum_measurements(prior.tokens, current.tokens), .Token_Budget, .Tokens) or_return
	measure(fold, policy.max_wall_ms, sum_measurements(prior.wall_ms, current.wall_ms), .Wall_Clock_Budget, .Wall_Clock) or_return
	measure(fold, policy.max_proposals, sum_measurements(prior.proposals, current.proposals), .Proposal_Budget, .Proposals) or_return
	if phase == .Live && policy.monitors_local {
		measure(fold, {enabled = true, limit = policy.stall_ms}, input.live.idle_ms, .Inactivity, .Inactivity) or_return
	}
	return prior, true
}

// The JSON and record readers use one allocator error channel for all nested
// parsing. Their boolean results alone cannot distinguish corruption from OOM.
@(private = "file")
Policy_Allocator :: struct {
	backing: mem.Allocator,
	failed: bool,
}

@(private = "file")
policy_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
                        loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Policy_Allocator)(data)
	if state.backing.procedure == nil {
		state.failed = true
		return nil, .Out_Of_Memory
	}
	bytes, err := state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, loc)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed: state.failed ||= err != nil
	case:
	}
	return bytes, err
}

// All output slices borrow the provided arena and the input. The scoped
// allocator wrapper is used synchronously and never escapes in an owner.
assess_run :: proc(input: Acceptance_Input, phase: Policy_Phase, allocator := context.allocator) -> Policy_Assessment {
	if phase == .Unset || input.task.kind != .Object || len(input.task.keys) != len(input.task.items) {return {}}
	policy, supported := run_policy(input.task)
	if !supported {return {validity = .Unsupported, phase = phase}}
	state := Policy_Allocator{backing = allocator}
	scratch := mem.Allocator{policy_allocate, &state}
	facts := input
	result := assessment_of(&facts, phase, policy, scratch)
	return {} if state.failed else result
}

@(private = "file")
assessment_of :: proc(input: ^Acceptance_Input, phase: Policy_Phase, policy: Run_Policy, allocator: mem.Allocator) -> Policy_Assessment {
	out := Policy_Assessment{validity = .Valid, phase = phase, policy = policy}
	ledger := Ledger{history_ok = true}
	fold: Guard_Fold
	varr, err := make([dynamic]Guard_Violation, allocator)
	if err != nil {return {}}
	fold.violations = varr
	if phase == .Report {
		status, known := session_status_of(text_of(input.outcome, "sessionStatus"))
		if !known || (status != .Completed && status != .Failed) {return {}}
		out.report_status = status
	}
	if phase == .Report || phase == .Human {
		if (phase == .Report || input.fresh_projection) && input.current.loaded &&
		   input.current.status != text_of(input.outcome, "sessionStatus") {return {}}
		if contract := member(input.task, "completion"); contract.kind != .Null {
			if _, typed := decode_record(contract, .Completion, allocator); !typed {return {}}
		}
		observed, readable := recorded(input, allocator)
		if !readable {return {}}
		ledger = observed
		if phase == .Report || input.fresh_projection {
			if ledger.history_ok && !bound_gates(input, &ledger, allocator) {
				ledger.history_ok = false
				clear(&ledger.gates)
			}
			if !ledger.history_ok {fold.missing += {.Gate_Evidence}}
		}
		out.gate_history = .Sound if ledger.history_ok else .Corrupt
		gates, gate_error := make([]Json, len(ledger.gates), allocator)
		if gate_error != nil {return {}}
		for gate, i in ledger.gates {gates[i] = gate.result}
		out.gate_results = gates
		completion, evaluated := completion_met(input, &ledger, phase, allocator)
		if !evaluated {return {}}
		out.completion = completion
	}
	if policy.active {
		prior, evaluated := fold_run(input, &ledger, policy, phase, &fold, allocator)
		if !evaluated {return {}}
		out.prior = prior
	}
	for retained in input.retained {
		// Only monitored live inactivity can be retained through normal progress.
		if !policy.monitors_local || retained.code != .Inactivity || retained.gate_id != "" ||
		   (phase != .Report && phase != .Human && phase != .Live) {return {}}
		if !violation(&fold, retained.code) {return {}}
	}
	slice.sort_by(fold.violations[:], proc(a, b: Guard_Violation) -> bool {
		return a.gate_id < b.gate_id if a.code == b.code else a.code < b.code
	})
	used := 0
	for entry in fold.violations {
		if used == 0 || fold.violations[used - 1] != entry {
			fold.violations[used] = entry
			used += 1
		}
	}
	missing, missing_error := make([]Missing_Policy_Fact, card(fold.missing), allocator)
	if missing_error != nil {return {}}
	i := 0
	for fact in Missing_Policy_Fact {
		if fact in fold.missing {missing[i] = fact; i += 1}
	}
	out.violations, out.missing, out.hard_limit = fold.violations[:used], missing, fold.hard_limit
	return out
}
