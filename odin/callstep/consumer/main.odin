package main

// External consumer of the public callstep surface: grammar, bounded inputs,
// selection facts and one decision cycle. It opens no store and starts nothing.

import "core:fmt"
import "core:mem"
import "core:os"
import cs ".."
import cd "../decide"

run :: proc(a: mem.Allocator) -> bool {
	args := []string{"w", "s", "--expected", "x", "--store", "/r", "--run-id", "1", "--timeout-ms", "9", "--max-steps", "1"}
	options, usage := cs.parse(args)
	if usage.code != .None || options.step != "s" {return false}
	variables := `{"name":"value","message":{"b":1,"a":2}}`
	inputs, err := cs.prepare_inputs(transmute([]u8)variables, true, nil, false, a)
	if err != .None {return false}
	defer cs.release_inputs(inputs)
	if inputs.n_pairs != 1 || cs.incoming(inputs) != `{"a":2,"b":1}` {return false}
	binding := cd.Binding{workflow = "w", step = "s", input = cs.fingerprint(inputs, nil)}
	facts := cd.Facts {
		run_right = true, admitted = true, live = true, source_match = true, route_approved = true,
		selected_unique = true, max_steps = 1, host_max = 1, plan_max = 1, timeout_ms = 1,
	}
	state, reserved := cd.reserve({}, binding, 1)
	if !reserved {return false}
	verdict: cd.Verdict
	state, verdict = cd.issue(state, binding, facts)
	if verdict != .Issue {return false}
	joined, settled: bool
	state, joined = cd.join(state, 1)
	state, settled = cd.settle(state, binding, 1, .Completed, false, false)
	return joined && settled && state.status == .Completed
}

main :: proc() {
	tracker: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracker, context.allocator)
	ok := run(mem.tracking_allocator(&tracker))
	ok = ok && len(tracker.allocation_map) == 0 && len(tracker.bad_free_array) == 0
	mem.tracking_allocator_destroy(&tracker)
	if !ok {os.exit(1)}
	fmt.println("callstep consumer ok")
}
