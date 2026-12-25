#+test
package taskcommand

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

@(private = "file")
open :: Admit_Facts{
	preflighted = true, runnable_state = true, consistent = true, version = 3, expected = 3, fence = 2,
	dependencies_met = true, local_placement = true, guard_supported = true,
}

@(private = "file")
held :: Lease_Facts{active = true, fence_matches = true, digest_matches = true, unexpired = true}

@(test)
run_admission_and_settlement_refuse_without_effect :: proc(t: ^testing.T) {
	testing.expect_value(t, admit(open), Advance{version = 4, fence = 3})
	cases := [?]struct{facts: Admit_Facts, want: Run_Refusal}{
		{open, .Not_Runnable}, {open, .Version_Conflict}, {open, .Attempt_Busy}, {open, .Counter_Overflow}, {open, .Rerun_Required},
		{open, .Counter_Overflow},
	}
	cases[0].facts.preflighted = false
	cases[1].facts.expected = 2
	cases[2].facts.busy = true
	cases[3].facts.version, cases[3].facts.expected = MAX_COUNTER - 1, MAX_COUNTER - 1
	cases[4].facts.prior_attempt = true
	cases[5].facts.fence = MAX_COUNTER - 1
	for c in cases {
		testing.expect_value(t, admit(c.facts), Advance{refusal = c.want, version = c.facts.version, fence = c.facts.fence})
	}

	done := Settle_Facts{running = true, lease = held, status = .Completed, completion_clear = true, version = 4, fence = 3}
	testing.expect_value(t, settle(done), Settlement{advance = {version = 5, fence = 4}, state = "succeeded"})
	lost := done
	lost.lease.digest_matches = false
	testing.expect_value(t, settle(lost).refusal, Run_Refusal.Lease_Lost)
	early := done
	early.status = .Running
	testing.expect_value(t, settle(early).refusal, Run_Refusal.Not_Terminal)
	gated := done
	gated.completion_clear = false
	testing.expect_value(t, settle(gated).state, "needsDecision")

	testing.expect_value(t, run_exit_code(.Completed, "", false, false, false), EXIT_SUCCESS)
	testing.expect_value(t, run_exit_code(.Completed, "", true, false, false), EXIT_FAILURE)
	testing.expect_value(t, run_exit_code(.Suspended, "", false, false, true), EXIT_SUSPENDED)
	testing.expect_value(t, run_exit_code(.Failed, LOOP_NOT_CONVERGING, false, false, false), EXIT_NOT_CONVERGING)
}

@(test)
run_rerun_close_and_recovery_are_guarded :: proc(t: ^testing.T) {
	again := open
	again.scheduled, again.prior_attempt, again.prior_latest, again.prior_reconciled = true, true, true, true
	again.prior_generation, again.prior_superseded, again.rerun_authorized = 1, 2, true
	testing.expect_value(t, admit(again), Advance{version = 4, fence = 3})
	for field in 0 ..< 6 {
		bad := again
		switch field {
		case 0: bad.scheduled = false
		case 1: bad.prior_latest = false
		case 2: bad.prior_reconciled = false
		case 3: bad.prior_superseded = 1
		case 4: bad.prior_generation = MAX_COUNTER
		case 5: bad.rerun_authorized = false
		}
		testing.expect_value(t, admit(bad).refusal, Run_Refusal.Rerun_Required)
	}

	owned := Close_Facts{running = true, lease = held, human_decides = true, version = 4, fence = 3}
	testing.expect_value(t, abort_run(owned), Settlement{advance = {version = 5, fence = 4}, state = "needsDecision"})
	testing.expect_value(t, cancel_run(owned).refusal, Run_Refusal.Not_Terminal)
	asked := owned
	asked.lease.cancel_pending = true
	testing.expect_value(t, cancel_run(asked), Settlement{advance = {version = 5, fence = 4}, state = "cancelled"})
	testing.expect_value(t, abort_run(asked).refusal, Run_Refusal.Cancellation_Pending)
	late := Settle_Facts{running = true, lease = asked.lease, status = .Completed, version = 4, fence = 3}
	testing.expect_value(t, settle(late).refusal, Run_Refusal.Cancellation_Pending)
	stranger := asked
	stranger.lease.digest_matches = false
	testing.expect_value(t, cancel_run(stranger).refusal, Run_Refusal.Lease_Lost)
	testing.expect_value(t, abort_run(stranger).refusal, Run_Refusal.Lease_Lost)
	expired := owned
	expired.lease.unexpired = false
	testing.expect_value(t, abort_run(expired).state, "needsDecision")
	strict := owned
	strict.human_decides = false
	testing.expect_value(t, abort_run(strict).state, "failed")

	orphan := Recover_Facts{running = true, terminal = true, fenced = true, superseded_by_fence = 3, task_fence = 3}
	testing.expect(t, recoverable(orphan))
	for field in 0 ..< 6 {
		bad := orphan
		switch field {
		case 0: bad.running = false
		case 1: bad.terminal = false
		case 2: bad.fenced = false
		case 3: bad.superseded_by_fence = 2
		case 4: bad.leased = true
		case 5: bad.cancel_pending = true
		}
		testing.expect(t, !recoverable(bad))
	}
}

@(test)
run_stored_version_and_lease_policy_are_strict :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	for text in ([]string{"0", "7", "9223372036854775807"}) {
		_, ok := counter_of({kind = .Number, text = text})
		testing.expect(t, ok, text)
	}
	for text in ([]string{"-1", "1.0", "1e3", "9223372036854775808", "99999999999999999999"}) {
		_, ok := counter_of({kind = .Number, text = text})
		testing.expect(t, !ok, text)
	}
	defaults, ok := lease_policy({kind = .Object})
	testing.expect(t, ok)
	testing.expect_value(t, defaults, Lease_Policy{ttl_nanos = 300_000_000_000, heartbeat_nanos = 15_000_000_000})
	for bad in ([]string{
		`{"guard":{"lease":{"ttlMs":0}}}`,
		`{"guard":{"lease":{"ttlMs":10,"heartbeatMs":10}}}`,
		`{"guard":{"lease":{"heartbeatMs":0}}}`,
		`{"guard":{"lease":{"ttlMs":9223372036855,"heartbeatMs":1}}}`,
		`{"guard":{"lease":{"ttlMs":"300000"}}}`,
		`{"guard":{"lease":1}}`,
	}) {
		task, parsed := json_parse(bad, arena)
		testing.expect(t, parsed)
		_, accepted := lease_policy(task)
		testing.expect(t, !accepted, bad)
	}
}

@(test)
run_definitions_and_projection_are_strict :: proc(t: ^testing.T) {
	storage: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&storage) == nil)
	defer virtual.arena_destroy(&storage)
	arena := virtual.arena_allocator(&storage)

	// A workflow "w" with one node list and the remaining members.
	define :: proc(nodes, rest: string, allocator: mem.Allocator) -> string {
		return strings.concatenate({`{"id":"w","nodes":[`, nodes, `],`, rest, `}`}, allocator)
	}
	node := `{"id":"n","kind":"plugin","pluginId":"noko/json-compose","version":"1","config":{"payload":{"value":"{{seed}}"}}}`
	two := `"steps":[{"id":"a","nodeId":"n","transitions":[{"toStepId":"b"}]},{"id":"b","nodeId":"n"}]`
	plain, ok := workflow_parse("w", define(node, two, arena), `{}`, arena)
	testing.expect(t, ok && len(plain.steps) == 2 && plain.steps[0].next == 1 && plain.steps[1].next == NO_STEP)

	filed, from_payload := workflow_parse("w", define(`{"id":"n","nodeFile":"node.json"}`, two, arena), strings.concatenate({`{"node.json":`, node, `}`}, arena), arena)
	testing.expect(t, from_payload && len(filed.steps) == 2)

	crossing := `"steps":[{"id":"a","nodeId":"n"},{"id":"b","nodeId":"n"}],"transitions":[{"fromStepId":"a","target":{"kind":"crossWorkflow","workflowId":"other","entryStepId":"x","resumeStepId":"b"}}]`
	call, called := workflow_parse("w", define(node, crossing, arena), `{}`, arena)
	testing.expect(t, called && call.steps[0].call == Call{workflow = "other", entry = "x", resume = "b"})

	looping := `"steps":[{"id":"a","nodeId":"n"}],"loops":[{"fromStepId":"a","maxIterations":3,"until":{"variable":"value","equals":1}}]`
	loop, looped := workflow_parse("w", define(node, looping, arena), `{}`, arena)
	testing.expect(t, looped && loop.steps[0].loop.limit == 3 && loop.steps[0].loop.to == 0)

	_, other_name := workflow_parse("v", define(node, two, arena), `{}`, arena)
	testing.expect(t, !other_name)
	for bad_node in ([]string{
		`{"id":"n","nodeType":"command","command":{"executable":"x"}}`,
		`{"id":"n","kind":"agent"}`,
		`{"id":"n","kind":"plugin","pluginId":"noko/other","version":"1","config":{}}`,
		`{"id":"n","nodeFile":"absent.json"}`,
	}) {
		_, accepted := workflow_parse("w", define(bad_node, two, arena), `{}`, arena)
		testing.expect(t, !accepted, bad_node)
	}
	for bad in ([]string{
		`"steps":[]`,
		`"steps":[{"id":"a","nodeId":"n"},{"id":"a","nodeId":"n"}]`,
		`"steps":[{"id":"a","nodeId":"missing"}]`,
		`"steps":[{"id":"a","nodeId":"n","transitions":[{"toStepId":"ghost"}]}]`,
		`"steps":[{"id":"a","nodeId":"n","transitions":[{"toStepId":"a"}]}]`,
		`"steps":[{"id":"a","nodeId":"n","transitions":[{"toStepId":"a","condition":"x"}]}]`,
		`"steps":[{"id":"a","nodeId":"n","transitions":[{"toStepId":"x","toWorkflowId":"o","resumeStepId":"ghost"}]}]`,
		`"steps":[{"id":"a","nodeId":"n"}],"loops":[{"fromStepId":"a","maxIterations":0}]`,
		`"steps":[{"id":"a","nodeId":"n"}],"handover":{}`,
	}) {
		_, accepted := workflow_parse("w", define(node, bad, arena), `{}`, arena)
		testing.expect(t, !accepted, bad)
	}

	task, read := json_parse(`{"state":"draft","extra":1,"id":"t","owner":{"lane":"l","x":1,"identity":"i"},"guard":{"x":2,"lease":{"heartbeatMs":1,"y":0,"ttlMs":2},"onViolation":"fail"}}`, arena)
	testing.expect(t, read)
	testing.expect_value(t, task_projection(task, arena), `{"id":"t","guard":{"onViolation":"fail","lease":{"ttlMs":2,"heartbeatMs":1}},"owner":{"identity":"i","lane":"l"},"state":"draft"}`)
}
