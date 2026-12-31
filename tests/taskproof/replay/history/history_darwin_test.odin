package history

import "core:mem"
import "core:os"
import "core:testing"

@(test)
taskproof_history_first_and_reopened_report :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s := Site{"History/native-first", 0}
	w := Replay{phase = "init"}
	defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
	if !testing.expect(t, init_store(&w.store, s, a)) {return}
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
	testing.expect_value(t, len(w.durable.output.missing), 1)
	testing.expect(t, advance(&w, s, {op = "reopen"}))
	testing.expect(t, advance(&w, s, {op = "reopen"}))
}

@(test)
taskproof_history_ordered_report_rollback :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s := Site{"History/native-rollback", 0}
	w := Replay{phase = "init"}
	defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
	if !testing.expect(t, init_store(&w.store, s, a)) {return}
	rows, err := make([dynamic]Judgment, 0, 3, a)
	if !testing.expect_value(t, err, nil) {return}
	w.rows = rows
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
	testing.expect(t, advance(&w, s, {op = "reopen"}))
}

@(test)
taskproof_history_prior_last_and_binding :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena, context.allocator, context.allocator)
	defer mem.dynamic_arena_destroy(&arena)
	a := mem.dynamic_arena_allocator(&arena)
	s := Site{"History/native-prior-last", 0}
	w := Replay{phase = "init"}
	defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
	if !testing.expect(t, init_store(&w.store, s, a)) {return}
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
		s := Site{"History/native-root-binding", 0}
		w := Replay{phase = "init"}
		defer if w.store.dir != "" {testing.expect_value(t, os.remove_all(w.store.dir), nil)}
		if !testing.expect(t, init_store(&w.store, s, a)) {return}
		rows, err := make([dynamic]Judgment, 0, 3, a)
		if !testing.expect_value(t, err, nil) {return}
		w.rows = rows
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
