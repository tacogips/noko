#+test
package taskcommand

import "core:mem"
import "core:mem/virtual"
import "core:testing"
import "core:strings"

@(private = "file")
policy_start :: Admit_Facts{
	preflighted = true, runnable_state = true, consistent = true, version = 3, expected = 3, fence = 2,
	dependencies_met = true, local_placement = true,
}

@(private = "file")
policy_report :: Settle_Facts{
	running = true, status = .Completed, version = 2, fence = 1,
	lease = {active = true, fence_matches = true, digest_matches = true, unexpired = true},
}

@(private = "file")
policy_json :: proc(t: ^testing.T, text: string, allocator: mem.Allocator, loc := #caller_location) -> Json {
	value, ok := json_parse(text, allocator)
	testing.expect(t, ok, loc = loc)
	return value
}

@(test)
native_policy_candidate_bounds_and_refusal_order :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	input := Acceptance_Input{task_id = "t", prior_count = {known = true}}
	for raw in ([]string{
		`{"guard":{"onViolation":"fail","budget":{}}}`,
		`{"guard":{"onViolation":"fail","budget":{"maxTokens":1}}}`,
		`{"guard":{"onViolation":"fail","budget":{"maxAttempts":18446744073709551616}}}`,
		`{"guard":{"onViolation":"fail","budget":{"maxWallClockMs":9223372036855}}}`,
		`{"guard":{"onViolation":"fail","budget":{"maxAttempts":1.0}}}`,
		`{"guard":{"onViolation":"fail","convergence":{"maxGateVisits":null}}}`,
		`{"guard":{"onViolation":"fail","inactivity":{"monitorIntervalMs":0,"stallTimeoutMs":50,"heartbeatBackends":["local"]}}}`,
		`{"guard":{"onViolation":"fail","inactivity":{"monitorIntervalMs":51,"stallTimeoutMs":50,"heartbeatBackends":["local"]}}}`,
	}) {
		input.task = policy_json(t, raw, arena)
		assessment := assess_run(input, .Candidate, arena)
		testing.expect_value(t, admit_with_policy(policy_start, assessment), Advance{refusal = .Guard_Unsupported, version = 3, fence = 2})
		busy := policy_start
		busy.busy = true
		testing.expect_value(t, admit_with_policy(busy, assessment).refusal, Run_Refusal.Attempt_Busy)
	}
	_, duplicate := json_parse(`{"guard":{"budget":{"maxAttempts":0,"maxAttempts":1}}}`, arena)
	testing.expect(t, !duplicate)
	input.task = policy_json(t, `{"guard":{"onViolation":"warn","budget":{"maxAttempts":1},"convergence":null,"inactivity":null}}`, arena)
	testing.expect_value(t, admit_with_policy(policy_start, assess_run(input, .Candidate, arena)), Advance{version = 4, fence = 3})
	input.prior_count = {known = true, value = 1}
	rerun := policy_start
	rerun.prior_attempt, rerun.scheduled, rerun.prior_latest, rerun.prior_reconciled = true, true, true, true
	rerun.prior_generation, rerun.prior_superseded, rerun.rerun_authorized = 1, 2, true
	testing.expect_value(t, admit_with_policy(rerun, assess_run(input, .Candidate, arena)), Advance{refusal = .Guard_Exhausted, version = 3, fence = 2})
	input.prior_count = {}
	testing.expect_value(t, admit_with_policy(rerun, assess_run(input, .Candidate, arena)).refusal, Run_Refusal.Guard_Evidence_Unavailable)
	input.task = policy_json(t, `{"guard":{"onViolation":"warn","budget":{"maxTotalTokens":0,"maxWallClockMs":0,"maxProposals":0,"maxAttempts":0}}}`, arena)
	input.prior_count = {known = true}
	zero := assess_run(input, .Candidate, arena)
	testing.expect(t, zero.hard_limit && len(zero.violations) == 4 && len(zero.missing) == 0)
	testing.expect_value(t, admit_with_policy(policy_start, Policy_Assessment{}).refusal, Run_Refusal.Guard_Evidence_Unavailable)
}

@(test)
native_policy_candidate_uses_all_bound_convergence_history :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	REJECT :: `{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"rejected","severityCounts":{"high":1,"medium":0,"low":0},"blockingFindings":[{"id":"a","severity":"high","message":"m"}],"residualRisks":[],"diagnostics":[]}`
	OTHER :: `{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"rejected","severityCounts":{"high":1,"medium":0,"low":0},"blockingFindings":[{"id":"b","severity":"high","message":"m"}],"residualRisks":[],"diagnostics":[]}`
	WRAP :: `{"id":"a","taskId":"t","sessionId":"s","outcome":{"sessionStatus":"completed","gateResults":[`
	input := Acceptance_Input{task_id = "t", prior_count = {known = true}}
	rerun := policy_start
	rerun.prior_attempt, rerun.scheduled, rerun.prior_latest, rerun.prior_reconciled = true, true, true, true
	rerun.prior_generation, rerun.prior_superseded, rerun.rerun_authorized = 1, 2, true
	for raw in ([]string{
		`{"guard":{"onViolation":"warn","convergence":{"maxGateVisits":2,"maxRepeatedFindingRounds":2}}}`,
		`{"guard":{"onViolation":"warn","convergence":{"maxGateVisits":2,"maxRepeatedFindingRounds":2},"budget":{"maxAttempts":3}}}`,
	}) {
		input.task = policy_json(t, raw, arena)
		input.prior_count, input.prior = {known = true}, nil
		testing.expect_value(t, admit_with_policy(policy_start, assess_run(input, .Candidate, arena)).refusal, Run_Refusal.None)
		input.prior_count = {known = true, value = 1}
		for example in ([]struct{payload: string, refusal: Run_Refusal}{
			{`{}`, .Guard_Evidence_Unavailable},
			{WRAP + `]}}`, .Guard_Evidence_Unavailable},
			{WRAP + REJECT + `]}}`, .None},
			{WRAP + REJECT + "," + OTHER + `]}}`, .None},
			{WRAP + REJECT + "," + REJECT + `]}}`, .Guard_Exhausted},
			{WRAP + REJECT + "," + OTHER + "," + REJECT + `]}}`, .Guard_Exhausted},
		}) {
			input.prior = {Prior_Attempt{id = "a", session = "s", payload = example.payload}}
			answer := admit_with_policy(rerun, assess_run(input, .Candidate, arena))
			testing.expect_value(t, answer.refusal, example.refusal)
		}
		input.prior[0].session = "foreign"
		testing.expect_value(t, admit_with_policy(rerun, assess_run(input, .Candidate, arena)).refusal, Run_Refusal.Guard_Evidence_Unavailable)
	}
}

@(test)
native_policy_budget_uses_measured_history_and_exact_runner_start :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	START :: `{"id":"d","task_id":"t","attempt_id":"a","producer":"runner","kind":{"kind":"start"},"created_at":"now"}`
	PROPOSAL :: `{"id":"p","task_id":"t","attempt_id":"a","producer":"human","kind":{"kind":"proposeWorkflowChange","proposal":{}},"reason":"r","caused_by":[],"created_at":"now"}`
	input := Acceptance_Input{
		task_id = "t", prior_count = {known = true, value = 1},
		task = policy_json(t, `{"guard":{"onViolation":"askDirector","budget":{"maxTotalTokens":10,"maxWallClockMs":50,"maxProposals":1}}}`, arena),
		prior = {Prior_Attempt{id = "a", session = "s",
			payload = `{"id":"a","sessionId":"s","taskId":"t","outcome":{"sessionStatus":"suspended","costs":[{"stepExecutionId":"e","totalTokens":99},{"stepExecutionId":"e","totalTokens":9}]}}`,
			stored = {loaded = true, status = "suspended", timed = true, duration_ms = 49}}},
		decisions = {Row_Text{id = "d", payload = START}},
		runner_starts = {Runner_Start_Binding{decision_id = "d", task_id = "t", attempt_id = "a", session_id = "s", row_session = "s", created_at = "now"}},
	}
	_, strict := decode_record(policy_json(t, START, arena), .Decision, arena)
	testing.expect(t, !strict)
	available := assess_run(input, .Candidate, arena)
	testing.expect(t, guards_clear(available))
	testing.expect_value(t, available.prior.tokens, Count_Fact{true, 9})
	testing.expect_value(t, available.prior.wall_ms, Count_Fact{true, 49})
	testing.expect_value(t, available.prior.proposals, Count_Fact{true, 0})
	input.runner_starts[0].row_session = "other"
	uncertain := assess_run(input, .Candidate, arena)
	testing.expect(t, len(uncertain.violations) == 0 && len(uncertain.missing) == 1)
	input.decisions = {Row_Text{id = "p", payload = `{"id":"p","task_id":"t","producer":"human","kind":{"kind":"proposeWorkflowChange"},"reason":"r","caused_by":[],"created_at":"now"}`}}
	malformed := assess_run(input, .Candidate, arena)
	testing.expect_value(t, malformed.prior.proposals, Count_Fact{})
	input.decisions = {Row_Text{id = "d", payload = START}}
	input.prior[0].stored.duration_ms = 50
	input.decisions = {input.decisions[0], Row_Text{id = "p", payload = PROPOSAL}}
	hard := assess_run(input, .Candidate, arena)
	if testing.expect(t, hard.hard_limit && len(hard.violations) == 2 && len(hard.missing) == 1) {
		testing.expect_value(t, hard.violations[0].code, Guard_Code.Wall_Clock_Budget)
		testing.expect_value(t, hard.violations[1].code, Guard_Code.Proposal_Budget)
	}
	input.prior[0].payload = `{"id":"a","sessionId":"s","taskId":"t","outcome":{"sessionStatus":"suspended","costs":[]}}`
	input.prior[0].stored.executions = {
		policy_json(t, `{"executionId":"e","tokens":18446744073709551615}`, arena),
		policy_json(t, `{"executionId":"f","tokens":1}`, arena),
	}
	capped := assess_run(input, .Candidate, arena)
	testing.expect_value(t, capped.prior.tokens, Count_Fact{true, max(u64)})
}

@(test)
native_policy_report_projects_every_visit_and_checks_latest_execution :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	YES :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}`
	NO :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"rejected","blockingFindingCount":1}}`
	SECOND :: `{"kind":"gate","payloadRef":{"kind":"inline","inline":{"gateId":"h","stepId":"s","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}}`
	VERIFIED :: `{"kind":"verification","payload":{"id":"v","outcome":"passed"}}`
	TASK :: `{"completion":{"gates":[{"id":"g","stepId":"s","required":true},{"id":"h","stepId":"s","required":true}],"verification":[{"name":"v","command":"never executed"}],"acceptance":[{"id":"c","statement":"checked","gateIds":["g","h"]}],"requiresHumanAccept":false},"guard":{"onViolation":"fail","budget":{"maxAttempts":1}}}`
	input := Acceptance_Input{
		task_id = "t", prior_count = {known = true},
		task = policy_json(t, TASK, arena),
		outcome = policy_json(t, `{"sessionStatus":"completed"}`, arena),
		current = {loaded = true, status = "completed", executions = {policy_json(t, `{"executionId":"e","stepId":"s","status":"completed","acceptedOutput":{"payload":{"loopGate":{"acceptance":{"met":true}}}}}`, arena)}},
		evidence = {NO, SECOND, YES, VERIFIED},
	}
	passed := assess_run(input, .Report, arena)
	testing.expect_value(t, settle_with_policy(policy_report, passed).settlement.state, "succeeded")
	if testing.expect(t, passed.gate_history == .Sound && len(passed.gate_results) == 3) {
		testing.expect_value(t, text_of(passed.gate_results[0], "decision"), "rejected")
		testing.expect_value(t, member(passed.gate_results[0], "diagnostics").items[0].text, "blocking finding identities unavailable")
		testing.expect_value(t, text_of(passed.gate_results[1], "gateId"), "h")
		testing.expect_value(t, text_of(passed.gate_results[2], "decision"), "accepted")
	}
	input.evidence = {YES, SECOND, NO, VERIFIED}
	refused := assess_run(input, .Report, arena)
	testing.expect(t, refused.gate_history == .Sound && !refused.completion.gates_clear)
	testing.expect_value(t, settle_with_policy(policy_report, refused).settlement.state, "needsDecision")
	input.evidence = {YES, SECOND, VERIFIED}
	initial := input.current.executions[0]
	input.current.executions = {initial, policy_json(t, `{"executionId":"new","stepId":"s","status":"completed"}`, arena)}
	stale := assess_run(input, .Report, arena)
	testing.expect(t, stale.gate_history == .Sound && !stale.completion.gates_clear)
	input.current.executions = {initial, initial}
	corrupt := assess_run(input, .Report, arena)
	testing.expect(t, corrupt.gate_history == .Corrupt && len(corrupt.gate_results) == 0)
	testing.expect_value(t, settle_with_policy(policy_report, corrupt).settlement.state, "needsDecision")
	input.current.executions = {initial}
	input.evidence = {YES, SECOND, `{"kind":"gate","payload":{}}`, VERIFIED}
	sticky := assess_run(input, .Report, arena)
	testing.expect(t, sticky.gate_history == .Corrupt && len(sticky.gate_results) == 0)
}

@(test)
native_policy_live_and_report_keep_distinct_dispositions :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	input := Acceptance_Input{task_id = "t", prior_count = {known = true}}
	prefix := policy_report
	prefix.status = .Running
	POLICY_A :: `{"director":{"agentWorkflow":{"name":"ungranted"},"humanEscalation":{"escalateOnGuardViolation":true}},"guard":{"inactivity":{"stallTimeoutMs":50,"monitorIntervalMs":10,"heartbeatBackends":["local"]},"onViolation":`
	POLICY_B :: `,"budget":{"maxWallClockMs":50}}}`
	for example in ([]struct{action, state: string, stop: bool}{
		{`"fail"`, "failed", true},
		{`"askDirector"`, "needsDecision", false},
		{`"warn"`, "", false},
	}) {
		raw, err := strings.concatenate([]string{POLICY_A, example.action, POLICY_B}, arena)
		if !testing.expect(t, err == nil) {return}
		input.task = policy_json(t, raw, arena)
		input.live = {prior = {wall_ms = {known = true}}, current = {wall_ms = {true, 49}}, idle_ms = {true, 49}}
		testing.expect(t, guards_clear(assess_run(input, .Live, arena)))
		input.live.idle_ms.value = 50
		idle := assess_run(input, .Live, arena)
		stall := settle_live_guard(prefix, idle)
		testing.expect_value(t, stall.stop, example.stop)
		testing.expect_value(t, stall.settlement.state, example.state)
		testing.expect_value(t, stall.failure_kind, "stalled" if example.state != "" else "")
		input.live.current.wall_ms.value = 50
		also_wall := assess_run(input, .Live, arena)
		hard := settle_live_guard(prefix, also_wall)
		testing.expect_value(t, hard.failure_kind, "budgetExceeded")
		testing.expect(t, hard.stop && hard.settlement.state == "failed" && hard.settlement.version == 3 && hard.settlement.fence == 2)
		cancel := prefix
		cancel.lease.cancel_pending = true
		testing.expect_value(t, settle_live_guard(cancel, also_wall).settlement.refusal, Run_Refusal.Cancellation_Pending)
		cancel.lease.digest_matches = false
		testing.expect_value(t, settle_live_guard(cancel, also_wall).settlement.refusal, Run_Refusal.Lease_Lost)
	}
	input.task = policy_json(t, `{"guard":{"onViolation":"warn","inactivity":{"stallTimeoutMs":50,"monitorIntervalMs":10,"heartbeatBackends":["local"]}}}`, arena)
	input.outcome = policy_json(t, `{"sessionStatus":"completed"}`, arena)
	input.current = {loaded = true, status = "completed"}
	input.retained = {Guard_Violation{code = .Inactivity}}
	warning := assess_run(input, .Report, arena)
	testing.expect_value(t, settle_with_policy(policy_report, warning).settlement.state, "needsDecision")
	testing.expect(t, !acceptance_clear(input, arena))
	input.retained = nil
	input.task = policy_json(t, `{"guard":{"onViolation":"warn","inactivity":{"stallTimeoutMs":50,"monitorIntervalMs":50,"heartbeatBackends":["official/example-sdk"]}}}`, arena)
	testing.expect(t, guards_clear(assess_run(input, .Live, arena)))
	input.task = policy_json(t, `{"guard":{"onViolation":"warn","budget":{"maxWallClockMs":50}}}`, arena)
	input.current.timed, input.current.duration_ms = true, 50
	budget := settle_with_policy(policy_report, assess_run(input, .Report, arena))
	testing.expect(t, budget.stop && budget.settlement.state == "failed" && budget.failure_kind == "")
	testing.expect_value(t, run_exit_code(.Completed, "", false, false, false), EXIT_SUCCESS)
	testing.expect_value(t, run_exit_code(.Failed, "budgetExceeded", false, false, false), EXIT_FAILURE)
}

@(test)
native_policy_report_counts_current_ledger_once_and_last_retryable_attempt :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	LEDGER :: `{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}`
	input := Acceptance_Input{
		task_id = "t", prior_count = {known = true},
		task = policy_json(t, `{"guard":{"onViolation":"warn","budget":{"maxAttempts":1},"convergence":{"maxGateVisits":1}},"director":{"deterministic":{"rerunOnAdapterFailure":true,"rerunOnNodeTimeout":false}}}`, arena),
		outcome = policy_json(t, `{"sessionStatus":"completed","gateResults":[{},{}]}`, arena),
		current = {loaded = true, status = "completed", executions = {policy_json(t, `{"executionId":"e","stepId":"s","status":"completed"}`, arena)}},
		evidence = {LEDGER},
	}
	first := assess_run(input, .Report, arena)
	testing.expect(t, guards_clear(first) && len(first.gate_results) == 1)
	testing.expect_value(t, settle_with_policy(policy_report, first).settlement.state, "succeeded")
	input.evidence = nil
	unjudged := assess_run(input, .Report, arena)
	testing.expect(t, len(unjudged.missing) == 1 && len(unjudged.violations) == 0)
	testing.expect_value(t, settle_with_policy(policy_report, unjudged).settlement.state, "needsDecision")
	input.evidence = {LEDGER, LEDGER}
	over := assess_run(input, .Report, arena)
	testing.expect(t, len(over.violations) == 1 && !over.hard_limit && len(over.gate_results) == 2)
	testing.expect_value(t, settle_with_policy(policy_report, over).settlement.state, "needsDecision")

	failed := policy_report
	failed.status = .Failed
	input.evidence = {LEDGER}
	input.outcome = policy_json(t, `{"sessionStatus":"failed"}`, arena)
	input.current.status = "failed"
	input.current.failure_kind = "nodeTimeout"
	testing.expect_value(t, settle_with_policy(failed, assess_run(input, .Report, arena)).settlement.state, "needsDecision")
	input.current.failure_kind = "adapterFailure"
	last := assess_run(input, .Report, arena)
	if testing.expect(t, last.hard_limit && len(last.violations) == 1) {
		testing.expect_value(t, last.violations[0].code, Guard_Code.Attempt_Budget)
	}
	exhausted := settle_with_policy(failed, last)
	testing.expect(t, exhausted.stop && exhausted.settlement.state == "failed")
	input.current.status = "completed"
	testing.expect_value(t, settle_with_policy(failed, assess_run(input, .Report, arena)).settlement.refusal, Run_Refusal.Guard_Evidence_Unavailable)
}

@(private = "file")
Policy_Test_Allocator :: struct {
	backing: mem.Allocator,
	attempts, fail_at: int,
}

@(private = "file")
policy_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                             old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	state := (^Policy_Test_Allocator)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		attempt := state.attempts
		state.attempts += 1
		if attempt == state.fail_at {return nil, .Out_Of_Memory}
	case:
	}
	return state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
native_policy_allocations_refuse_without_partial_projection :: proc(t: ^testing.T) {
	storage: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&storage) == nil) {return}
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)
	input := Acceptance_Input{
		task_id = "t", prior_count = {known = true},
		task = policy_json(t, `{"completion":{"gates":[{"id":"g","stepId":"s","required":true}],"verification":[],"acceptance":[],"requiresHumanAccept":false},"guard":{"onViolation":"fail","convergence":{"maxGateVisits":1}}}`, arena),
		outcome = policy_json(t, `{"sessionStatus":"completed"}`, arena),
		current = {loaded = true, status = "completed", executions = {policy_json(t, `{"executionId":"e","stepId":"s","status":"completed"}`, arena)}},
		evidence = {`{"kind":"gate","payload":{"gateId":"g","stepId":"s","stepExecutionId":"e","decision":"accepted","blockingFindingCount":0}}`},
	}
	run :: proc(t: ^testing.T, input: Acceptance_Input, fail_at: int) -> (valid: bool, attempts: int) {
		scratch: virtual.Arena
		if !testing.expect(t, virtual.arena_init_growing(&scratch) == nil) {return}
		defer virtual.arena_destroy(&scratch)
		fault := Policy_Test_Allocator{backing = virtual.arena_allocator(&scratch), fail_at = fail_at}
		assessment := assess_run(input, .Report, mem.Allocator{policy_test_allocate, &fault})
		if fail_at < 0 {
			return settle_with_policy(policy_report, assessment).settlement.state == "succeeded", fault.attempts
		}
		return assessment.validity == .Invalid && len(assessment.gate_results) == 0 &&
			settle_with_policy(policy_report, assessment).settlement.refusal == .Guard_Evidence_Unavailable, fault.attempts
	}
	normal, count := run(t, input, -1)
	testing.expect(t, normal && count > 10)
	for i in 0 ..< count {
		refused, reached := run(t, input, i)
		testing.expectf(t, refused && reached > i, "allocation %d did not refuse the report", i)
	}
}
