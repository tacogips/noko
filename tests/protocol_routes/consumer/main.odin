// An external, offline consumer of the adapter's protocol entry. It owns nothing
// but the public API: authorize_protocol, run_protocol_step and the older entry
// points. The harness supplies the scenario, a private launcher, an empty working
// directory and an empty scratch root, and counts the launches the launcher
// itself records. One line is printed per scenario:
//   <reason> <opens> <prompts> <closes>
package main

import "core:fmt"
import "core:mem"
import "core:os"
import adapter "../../../odin/adapter"
import agent "../../../vendor/miko/agent"

MODEL :: "openai/gpt-test"

// An allocator that fails every request after `left` successful ones.
Flaky :: struct {
	left:    int,
	backing: mem.Allocator,
}

flaky_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	f := (^Flaky)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left <= 0 {
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

cancelled :: proc(_: rawptr) -> bool {
	return true
}

identity :: proc() -> adapter.Step_Identity {
	return {"run-1", "protocol", "worker", 1}
}

step_for :: proc(route: adapter.Route, model, prompt: string) -> adapter.Step {
	return adapter.Step{identity = identity(), route = route, permission = .Deny_All, model = model, prompt = prompt}
}

line :: proc(o: adapter.Step_Outcome) {
	fmt.println(o.reason, o.counts.opens, o.counts.prompts, o.counts.closes)
}

main :: proc() {
	assert(len(os.args) >= 6)
	scenario, executable, work, scratch, prompt := os.args[1], os.args[2], os.args[3], os.args[4], os.args[5]
	a := context.allocator
	route := adapter.Route.Pi_Rpc

	if scenario == "faults" {
		// Every allocation of the grant can fail at every position; nothing leaks and
		// the value that comes back can never dispatch.
		for k in 0 ..< 6 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			flaky := Flaky{left = k, backing = mem.tracking_allocator(&track)}
			fa := mem.Allocator{procedure = flaky_proc, data = &flaky}
			auth, ok := adapter.authorize_protocol(identity(), route, executable, work, scratch, MODEL, fa)
			if ok {
				assert(k >= 4) // four strings, so four allocations
				assert(auth.state == .Fresh)
				adapter.free_protocol_authorization(&auth, fa)
			} else {
				assert(auth.state == .Spent)
				out := adapter.run_protocol_step(step_for(route, MODEL, prompt), &auth, {}, {}, {}, a)
				assert(out.reason == .Duplicate_Dispatch && out.counts.opens == 0)
				adapter.free_step_outcome(&out, a)
			}
			assert(len(track.allocation_map) == 0)
			mem.tracking_allocator_destroy(&track)
		}
		fmt.println("faults ok")
		return
	}

	// The grant owns copies: overwriting the source buffers afterwards changes nothing.
	exe_buf := make([]u8, len(executable), a)
	copy(exe_buf, executable)
	model_buf := make([]u8, len(MODEL), a)
	copy(model_buf, MODEL)
	auth, ok := adapter.authorize_protocol(identity(), route, string(exe_buf), work, scratch, string(model_buf), a)
	assert(ok && auth.state == .Fresh)
	defer adapter.free_protocol_authorization(&auth, a)
	for i in 0 ..< len(exe_buf) {
		exe_buf[i] = 'X'
	}
	for i in 0 ..< len(model_buf) {
		model_buf[i] = 'Y'
	}

	step := step_for(route, MODEL, prompt)
	limits := adapter.Limits{deadline_ms = 20_000}
	cancel := agent.Cancel{}
	switch scenario {
	case "route_mismatch":
		step.route = .Cursor_Acp
	case "model_mismatch":
		step.model = "openai/gpt-other"
	case "model_default":
		step.model = "pi"
	case "effort":
		step.effort = .None
	case "effort_medium":
		step.effort = .Medium
	case "tools":
		step.tools = .WebSearch
	case "feature":
		step.requested = {.Session_Reuse}
	case "system_prompt":
		step.system_prompt = "be brief"
	case "permission":
		step.permission = .Unspecified
	case "blank":
		step.prompt = "  "
	case "cancelled":
		cancel.requested = cancelled
	case "foreign_route":
		step.route = .Claude_Code
	case "limits":
		limits.deadline_ms = adapter.MAX_DEADLINE_MS + 1
	}

	out: adapter.Step_Outcome
	switch scenario {
	case "foreign_claude":
		// A protocol grant presented to the Claude entry never reaches a driver.
		env := [?]agent.Env_Entry{{"HOME", work}, {"PATH", "/usr/bin:/bin"}}
		launch := adapter.Launch{executable = executable, working_dir = work, env = env[:]}
		out = adapter.run_claude_step(step, &auth, launch, limits, {}, cancel, a)
	case "foreign_codex":
		launch := adapter.Launch{executable = executable, working_dir = work, trusted_profile = true}
		step.route = .Codex
		out = adapter.run_codex_step(step, &auth, launch, limits, {}, cancel, a)
	case "wrong_grant_route":
		other, other_ok := adapter.authorize_protocol(identity(), .Muse_Acp, executable, work, scratch, "muse-model", a)
		assert(other_ok)
		defer adapter.free_protocol_authorization(&other, a)
		out = adapter.run_protocol_step(step, &other, limits, {}, cancel, a)
	case "spawn_failure":
		missing, missing_ok := adapter.authorize_protocol(identity(), route, fmt.tprintf("%s-missing/launcher", scratch), work, scratch, MODEL, a)
		assert(missing_ok)
		defer adapter.free_protocol_authorization(&missing, a)
		out = adapter.run_protocol_step(step, &missing, limits, {}, cancel, a)
	case:
		out = adapter.run_protocol_step(step, &auth, limits, {}, cancel, a)
	}
	defer adapter.free_step_outcome(&out, a)
	assert(auth.state == .Spent || scenario == "wrong_grant_route" || scenario == "spawn_failure")
	if out.reason == .None {
		assert(out.turn_completed && out.stop == .Completed && !out.cleanup_failed && !out.unknown_outcome)
		assert(len(out.result_text) > 0 && out.evidence == adapter.ALL_EVIDENCE)
	} else {
		assert(len(out.result_text) == 0)
	}
	line(out)

	// A consumed grant cannot launch again, whatever the first outcome was.
	if scenario == "ok" {
		again := adapter.run_protocol_step(step_for(route, MODEL, prompt), &auth, limits, {}, {}, a)
		defer adapter.free_step_outcome(&again, a)
		assert(again.reason == .Duplicate_Dispatch)
		assert(again.counts.opens == 0 && again.counts.prompts == 0 && again.counts.closes == 0)
		line(again)
	}
}
