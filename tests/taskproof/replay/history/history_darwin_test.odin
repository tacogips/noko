#+build darwin
package history

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import tc "../../../../odin/taskcommand"
import local "../../../../odin/taskreconcile/local"
import q "../../../../vendor/raven/quint-odin"

@(test)
taskproof_history_maximum_rounds_trace :: proc(t: ^testing.T) {
	// Keep the init and first failing operation from the saved directed trace.
	sample := #load("scalar_rounds_maximum.itf.json")
	trace: q.Trace
	if !testing.expect_value(t, q.parse_trace(&trace, sample, context.allocator), nil) {return}
	defer q.destroy_trace(&trace)
	testing.expect(t, check_trace("scalar_rounds_maximum.itf.json", &trace, context.allocator))
}

@(test)
taskproof_history_first_and_reopened_report :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s := Site{path = "History/native-first"}
	w: Replay
	defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
	if !testing.expect(t, init_replay(&w, s, a)) {return}
	if !testing.expect(t, advance(&w, s, {op = "select", fixture = "first"})) {return}
	if !testing.expect(t, advance(&w, s, {op = "assess"})) {return}
	testing.expect_value(t, w.result.state, "running")
	if !testing.expect(t, advance(&w, s, {op = "commit"})) {return}
	testing.expect_value(t, w.durable.version, 2)
	testing.expect_value(t, w.durable.fence, 1)

	if !testing.expect(t, advance(&w, s, {op = "report"})) {return}
	testing.expect_value(t, w.result.state, "needsDecision")
	testing.expect_value(t, len(w.result.missing), 1)
	if !testing.expect(t, advance(&w, s, {op = "commit"})) {return}
	testing.expect_value(t, w.durable.phase, "needsDecision")
	testing.expect_value(t, w.durable.version, 3)
	testing.expect_value(t, w.durable.fence, 2)
	if testing.expect_value(t, len(w.durable.output.missing), 1) {
		testing.expect_value(t, w.durable.output.missing[0], "convergence")
	}
	testing.expect(t, advance(&w, s, {op = "reopen"}))
	testing.expect(t, advance(&w, s, {op = "reopen"}))
}

@(test)
taskproof_history_ordered_report_rollback :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s := Site{path = "History/native-rollback"}
	w: Replay
	defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
	if !testing.expect(t, init_replay(&w, s, a)) {return}
	if !testing.expect(t, advance(&w, s, {op = "select", fixture = "order"})) {return}
	ordered := [3]Judgment{
		{"g", "e", "review", "rejected", "A"},
		{"h", "e", "review", "accepted", ""},
		{"g", "e", "review", "accepted", ""},
	}
	for row in ordered {
		if !testing.expect(t, advance(&w, s, {op = "append", row = row})) {return}
	}
	if !testing.expect(t, advance(&w, s, {op = "assess"})) {return}
	testing.expect(t, w.result.clear)
	testing.expect_value(t, w.result.state, "succeeded")
	if testing.expect_value(t, len(w.result.rows), len(ordered)) {
		for row, i in ordered {testing.expect_value(t, w.result.rows[i], row)}
	}
	if !testing.expect(t, advance(&w, s, {op = "rollback"})) {return}
	testing.expect_value(t, w.durable.phase, "running")
	testing.expect_value(t, w.durable.version, 2)
	testing.expect_value(t, w.durable.fence, 1)
	if !testing.expect(t, advance(&w, s, {op = "reopen"})) {return}

	// The cut restored the stopped registration. The same owner can publish
	// once with the trigger gone, preserving the evidence insertion order.
	receipt, failure, refusal := settle(&w)
	if !testing.expect_value(t, failure, "") || !testing.expect_value(t, refusal, tc.Run_Refusal.None) {return}
	testing.expect(t, check_receipt(s, w.owner, receipt))
	task, read := read_task(w.store, s)
	if !testing.expect(t, read) {return}
	testing.expect_value(t, task.phase, "succeeded")
	testing.expect_value(t, task.version, 3)
	testing.expect_value(t, task.fence, 2)
	output, projected := report_projection(&w, s, task)
	if !testing.expect(t, projected) {return}
	if testing.expect_value(t, len(output.rows), len(ordered)) {
		for row, i in ordered {testing.expect_value(t, output.rows[i], row)}
	}
	testing.expect_value(t, output.visits_g, 2)
	testing.expect_value(t, output.visits_h, 1)
}

@(test)
taskproof_history_registered_rerun_commit_and_veto :: proc(t: ^testing.T) {
	for operation in ([2]string{"rollback", "commit"}) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		s := Site{path = operation}
		w: Replay
		defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
		if !testing.expect(t, init_replay(&w, s, a)) {return}
		if !testing.expect(t, advance(&w, s, {op = "select", fixture = "single"})) {return}
		if !testing.expect(t, advance(&w, s, {op = "append", row = {"g", "e", "review", "accepted", ""}})) {return}
		if !testing.expect(t, advance(&w, s, {op = "assess"})) {return}
		testing.expect_value(t, w.result.refusal, "")
		testing.expect_value(t, w.result.visits_g, 1)
		if !testing.expect(t, advance(&w, s, {op = operation})) {return}
		if operation == "commit" {
			testing.expect_value(t, w.owner.generation, 2)
			testing.expect_value(t, w.durable.phase, "running")
			testing.expect_value(t, w.durable.version, 5)
			testing.expect_value(t, w.durable.fence, 3)
			testing.expect_value(t, w.durable.output.visits_g, 1)
		} else {
			testing.expect_value(t, w.owner.ticket, 0)
			testing.expect_value(t, w.durable.phase, "scheduled")
			testing.expect_value(t, w.durable.version, 4)
			testing.expect_value(t, w.durable.fence, 2)
		}
		testing.expect(t, advance(&w, s, {op = "reopen"}))
	}
}

@(test)
taskproof_history_human_acceptance_uses_persisted_judgment :: proc(t: ^testing.T) {
	for example in ([2]struct{fixture: string, row: Judgment, clear: bool}{
		{"human", {"g", "e", "review", "rejected", "A"}, false},
		{"human_clear", {"g", "e", "review", "accepted", ""}, true},
	}) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		s := Site{path = example.fixture}
		w: Replay
		defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
		if !testing.expect(t, init_replay(&w, s, a)) {return}
		if !testing.expect(t, advance(&w, s, {op = "select", fixture = example.fixture})) {return}
		if !testing.expect(t, advance(&w, s, {op = "append", row = example.row})) {return}
		if !testing.expect(t, advance(&w, s, {op = "assess"})) {return}
		testing.expect_value(t, w.result.clear, example.clear)
		testing.expect_value(t, w.result.refusal, "" if example.clear else "Acceptance_Not_Clear")
		if !testing.expect(t, advance(&w, s, {op = "commit"})) {return}
		testing.expect_value(t, w.durable.phase, "needsDecision")
		testing.expect_value(t, w.durable.version, 3)
		testing.expect_value(t, w.durable.fence, 2)
		if !testing.expect(t, advance(&w, s, {op = "reopen"})) {return}
		if example.clear {
			accept := local.Decide_Input{
				task = w.owner.task, principal = "fixture", decision_id = "accept",
				expected = 3, choice = .Accept,
			}
			// Keep the accepted ledger and change only its persisted judgment.
			unbound := example.row
			unbound.execution = "new"
			changed, built := join_json({gate_json(unbound, a)}, a)
			if !testing.expect(t, built && set_list(&w, s, changed, true)) {return}
			before, captured := read_durable_rows(w.store, s)
			if !testing.expect(t, captured) {return}
			refusal := local.decide_task(w.store.path, accept, NOW, a)
			if !testing.expect_value(t, refusal, tc.refusal_message(.Completion_Unmet)) {return}
			after, read_after := read_durable_rows(w.store, s)
			if !testing.expect(t, read_after && unchanged(s, before, after)) {return}

			original, restored := join_json({gate_json(example.row, a)}, a)
			if !testing.expect(t, restored && set_list(&w, s, original, true)) {return}
			failure := local.decide_task(w.store.path, accept, NOW, a)
			if !testing.expect_value(t, failure, "") {return}
			task, read := read_task(w.store, s)
			if !testing.expect(t, read) {return}
			testing.expect_value(t, task.phase, "succeeded")
			testing.expect_value(t, task.version, 4)
			testing.expect_value(t, task.fence, 2)
		}
	}
}

@(test)
taskproof_history_reports_proven_rounds_with_unknown_identity :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s := Site{path = "History/native-unknown-report"}
	w: Replay
	defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
	if !testing.expect(t, init_replay(&w, s, a)) {return}
	if !testing.expect(t, advance(&w, s, {op = "select", fixture = "repeat"})) {return}
	for finding in ([3]string{"", "A", "A"}) {
		if !testing.expect(t, advance(&w, s, {op = "append", row = {"g", "e", "review", "rejected", finding}})) {return}
	}
	if !testing.expect(t, advance(&w, s, {op = "assess"})) {return}
	if !testing.expect_value(t, w.result.rounds_g, 2) {return}
	if !testing.expect(t, advance(&w, s, {op = "commit"})) {return}
	testing.expect_value(t, w.durable.phase, "needsDecision")
	testing.expect_value(t, w.durable.output.visits_g, 3)
	testing.expect_value(t, w.durable.output.rounds_g, 2)
	if testing.expect_value(t, len(w.durable.output.violations), 2) {
		testing.expect_value(t, w.durable.output.violations[0], "gateVisits:g")
		testing.expect_value(t, w.durable.output.violations[1], "repeatedFindings:g")
	}
	if testing.expect_value(t, len(w.durable.output.missing), 1) {
		testing.expect_value(t, w.durable.output.missing[0], "convergence")
	}
	testing.expect(t, !w.durable.output.clear && !w.durable.output.stop)
	testing.expect(t, advance(&w, s, {op = "reopen"}))
}

@(test)
taskproof_history_zero_round_threshold_distinguishes_absent_and_unknown :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	task, parsed := tc.json_parse(
		`{"guard":{"onViolation":"warn","convergence":{"maxRepeatedFindingRounds":0}}}`, a)
	if !testing.expect(t, parsed) {return}
	input := tc.Acceptance_Input{task = task, task_id = "t", prior_count = {true, 0}}
	empty := tc.assess_run(input, .Candidate, a)
	testing.expect(t, tc.guards_clear(empty))

	input.prior_count.value = 1
	input.prior = {tc.Prior_Attempt{id = "a", session = "a"}}
	PREFIX :: `{"id":"a","sessionId":"a","taskId":"t","outcome":{"sessionStatus":"completed","gateResults":[`
	input.prior[0].payload = PREFIX + `]}}`
	unavailable := tc.assess_run(input, .Candidate, a)
	testing.expect_value(t, unavailable.validity, tc.Policy_Validity.Valid)
	testing.expect_value(t, len(unavailable.violations), 0)
	if testing.expect_value(t, len(unavailable.missing), 1) {
		testing.expect_value(t, unavailable.missing[0], tc.Missing_Policy_Fact.Convergence)
	}

	for verdict in ([2]string{"rejected", "accepted"}) {
		row := gate_json({"g", "e", "review", verdict, ""}, a)
		payload, allocation := strings.concatenate({PREFIX, row, `]}}`}, a)
		if !testing.expect_value(t, allocation, nil) {return}
		input.prior[0].payload = payload
		measured := tc.assess_run(input, .Candidate, a)
		testing.expect_value(t, measured.validity, tc.Policy_Validity.Valid)
		if verdict == "rejected" {
			testing.expect_value(t, len(measured.violations), 0)
			if testing.expect_value(t, len(measured.missing), 1) {
				testing.expect_value(t, measured.missing[0], tc.Missing_Policy_Fact.Convergence)
			}
		} else {
			testing.expect_value(t, len(measured.missing), 0)
			if testing.expect_value(t, len(measured.violations), 1) {
				testing.expect_value(t, measured.violations[0], tc.Guard_Violation{.Repeated_Findings, "g"})
			}
		}
	}
}

@(test)
taskproof_history_scalar_fixture_boundaries :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	for example, index in ([?]struct{kind, edge, refusal: string, violation, missing: bool}{
		{"attempt", "maximum", "Guard_Exhausted", true, false},
		{"attempt", "overflow", "Guard_Unsupported", false, false},
		{"token", "unknown", "Guard_Exhausted", true, true},
		{"wall", "maximum", "Guard_Exhausted", true, false},
		{"wall", "overflow", "Guard_Unsupported", false, false},
		{"proposal", "over", "Guard_Exhausted", true, false},
		{"proposal", "maximum", "Guard_Exhausted", true, false},
		{"visits", "disabled", "", false, false},
		{"visits", "zero", "", false, false},
		{"visits", "equal", "", false, false},
		{"visits", "over", "Guard_Exhausted", true, false},
		{"visits", "unknown", "Guard_Evidence_Unavailable", false, true},
		{"visits", "maximum", "", false, false},
		{"visits", "overflow", "Guard_Unsupported", false, false},
		{"rounds", "disabled", "", false, false},
		{"rounds", "zero", "Guard_Exhausted", true, false},
		{"rounds", "below", "", false, false},
		{"rounds", "equal", "Guard_Exhausted", true, false},
		{"rounds", "unknown", "Guard_Exhausted", true, true},
		{"rounds", "maximum", "Guard_Exhausted", true, false},
		{"rounds", "overflow", "Guard_Unsupported", false, false},
		{"stall", "maximum", "Guard_Exhausted", true, false},
		{"monitor", "equal", "", false, false},
		{"monitor", "over", "Guard_Unsupported", false, false},
	}) {
		s := Site{path = "History/native-scalar", row = index}
		actual, ok := scalar(s, {op = "scalar", kind = example.kind, edge = example.edge}, a)
		if !testing.expectf(t, ok, "%s/%s yields a native assessment", example.kind, example.edge) {continue}
		testing.expect_value(t, actual.refusal, example.refusal)
		if testing.expect_value(t, len(actual.violations), int(example.violation)) && example.violation {
			testing.expect_value(t, actual.violations[0], example.kind)
		}
		if testing.expect_value(t, len(actual.missing), int(example.missing)) && example.missing {
			testing.expect_value(t, actual.missing[0], example.kind)
		}
	}
}

@(test)
taskproof_history_prior_last_and_binding :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s := Site{path = "History/native-prior-last"}
	w: Replay
	defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
	if !testing.expect(t, init_replay(&w, s, a)) {return}
	if !testing.expect(t, advance(&w, s, {op = "select", fixture = "prior_last"})) {return}
	if !testing.expect(t, advance(&w, s, {op = "assess"})) {return}
	testing.expect_value(t, w.result.refusal, "Guard_Exhausted")
	if !testing.expect(t, advance(&w, s, {op = "commit"})) {return}
	testing.expect_value(t, w.durable.phase, "scheduled")
	testing.expect_value(t, w.durable.version, 4)
	testing.expect_value(t, w.durable.fence, 2)
	for edge, i in ([3]string{"bound", "unbound", "proposal"}) {
		actual, ok := scalar(s, {op = "scalar", kind = "binding", edge = edge}, a)
		expected := [3]string{"", "Guard_Evidence_Unavailable", "Guard_Exhausted"}
		if testing.expect(t, ok) {testing.expect_value(t, actual.refusal, expected[i])}
	}
}

@(test)
taskproof_history_persisted_repeat_and_root_binding :: proc(t: ^testing.T) {
	for example in ([]struct {name: string, judgments, persisted: int, missing: []string}{
		{"repeat", 2, 2, {}},
		{"stale", 1, 1, {}},
		{"duplicate", 1, 0, {"convergence", "gateEvidence"}},
		{"corrupt", 1, 0, {"convergence", "gateEvidence"}},
	}) {
		arena: mem.Dynamic_Arena
		mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
		defer mem.dynamic_arena_destroy(&arena)
		a := mem.dynamic_arena_allocator(&arena)
		s := Site{path = example.name}
		w: Replay
		defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
		if !testing.expect(t, init_replay(&w, s, a)) {return}
		if !testing.expect(t, advance(&w, s, {op = "select", fixture = example.name})) {return}
		for _ in 0 ..< example.judgments {
			if !testing.expect(t, advance(&w, s, {op = "append", row = {"g", "e", "review", "accepted", ""}})) {return}
		}
		if !testing.expect(t, advance(&w, s, {op = "assess"})) {return}
		if !testing.expect(t, advance(&w, s, {op = "commit"})) {return}
		testing.expect_value(t, w.durable.phase, "needsDecision")
		testing.expect_value(t, len(w.durable.output.rows), example.persisted)
		testing.expect_value(t, w.durable.output.visits_g, u64(example.persisted))
		if testing.expect_value(t, len(w.durable.output.missing), len(example.missing)) {
			for fact, i in example.missing {testing.expect_value(t, w.durable.output.missing[i], fact)}
		}
		testing.expect(t, advance(&w, s, {op = "reopen"}))
	}
}
