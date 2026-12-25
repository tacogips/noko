// An external, offline consumer of the adapter's Cursor entry. It owns nothing but
// the public API: authorize_cursor, run_cursor_step and the older entry points. It
// imports no CLI package. The harness supplies the scenario, a private launcher
// and three empty directories, and counts the launches the launcher itself
// records. One line is printed per scenario:
//   <reason> <opens> <prompts> <closes>
package main

import "core:fmt"
import "core:mem"
import "core:os"
import adapter "../../../odin/adapter"
import agent "../../../vendor/miko/agent"

MODEL :: "composer-test.1"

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
	return {"run-1", "cursor", "worker", 1}
}

step_for :: proc(route: adapter.Route, model, prompt: string) -> adapter.Step {
	return adapter.Step{identity = identity(), route = route, permission = .Deny_All, model = model, prompt = prompt}
}

line :: proc(o: adapter.Step_Outcome) {
	fmt.println(o.reason, o.counts.opens, o.counts.prompts, o.counts.closes)
}

// Every allocation of the whole run goes through a tracking allocator, so a leak
// or a double free of the grant, the outcome or Miko's storage fails the gate.
main :: proc() {
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	body(mem.tracking_allocator(&track))
	assert(len(track.allocation_map) == 0)
	assert(len(track.bad_free_array) == 0)
	mem.tracking_allocator_destroy(&track)
}

body :: proc(a: mem.Allocator) {
	assert(len(os.args) >= 7)
	scenario, executable, work, home, tmp, prompt := os.args[1], os.args[2], os.args[3], os.args[4], os.args[5], os.args[6]

	if scenario == "route_ids" {
		// The route enum is frozen: 0 to 8 keep their values and Cursor is appended.
		for r in ([?]adapter.Route{
			.Unspecified, .Claude_Code, .Codex, .Antigravity, .Pi_Rpc, .Cursor_Acp, .Kiro_Acp, .OpenCode_Acp, .Muse_Acp, .Cursor,
		}) {
			fmt.printf("%d ", int(r))
		}
		fmt.println(int(adapter.Route.Cursor_Acp), int(adapter.Route.Cursor))
		return
	}

	if scenario == "faults" {
		// Every allocation of the grant can fail at every position. Nothing leaks and
		// the value that comes back can never dispatch.
		for k in 0 ..< 7 {
			track: mem.Tracking_Allocator
			mem.tracking_allocator_init(&track, context.allocator)
			flaky := Flaky{left = k, backing = mem.tracking_allocator(&track)}
			fa := mem.Allocator{procedure = flaky_proc, data = &flaky}
			auth, ok := adapter.authorize_cursor(identity(), executable, work, home, tmp, MODEL, fa)
			if ok {
				assert(k >= 5) // five strings, so five allocations
				assert(auth.state == .Fresh)
				adapter.free_cursor_authorization(&auth, fa)
			} else {
				assert(auth.state == .Spent)
				launch := adapter.Launch{executable = executable, working_dir = work, home = home, tmp_dir = tmp, trusted_profile = true}
				out := adapter.run_cursor_step(step_for(.Cursor, MODEL, prompt), &auth, launch, {}, {}, {}, a)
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
	defer delete(exe_buf, a)
	copy(exe_buf, executable)
	model_buf := make([]u8, len(MODEL), a)
	defer delete(model_buf, a)
	copy(model_buf, MODEL)
	auth, ok := adapter.authorize_cursor(identity(), string(exe_buf), work, home, tmp, string(model_buf), a)
	assert(ok && auth.state == .Fresh)
	defer adapter.free_cursor_authorization(&auth, a)
	for i in 0 ..< len(exe_buf) {
		exe_buf[i] = 'X'
	}
	for i in 0 ..< len(model_buf) {
		model_buf[i] = 'Y'
	}

	step := step_for(.Cursor, MODEL, prompt)
	launch := adapter.Launch{executable = executable, working_dir = work, home = home, tmp_dir = tmp, trusted_profile = true}
	limits := adapter.Limits{deadline_ms = 20_000}
	cancel := agent.Cancel{}
	switch scenario {
	case "acp_route":
		step.route = .Cursor_Acp
	case "model_mismatch":
		step.model = "composer-other"
	case "model_colon":
		step.model = "a b"
	case "effort":
		step.effort = .None
	case "tools":
		step.tools = .WebSearch
	case "feature":
		step.requested = {.Session_Reuse}
	case "system_prompt":
		step.system_prompt = "be brief"
	case "permission":
		step.permission = .Unspecified
	case "untrusted":
		launch.trusted_profile = false
	case "blank":
		step.prompt = "  "
	case "cancelled":
		cancel.requested = cancelled
	case "foreign_route":
		step.route = .Claude_Code
	case "limits":
		limits.deadline_ms = adapter.MAX_DEADLINE_MS + 1
	case "env":
		env := [?]agent.Env_Entry{{"HOME", home}}
		launch.env = env[:]
	case "path_changed":
		launch.working_dir = home
	}

	out: adapter.Step_Outcome
	switch scenario {
	case "foreign_claude":
		// A Cursor grant presented to the Claude entry never reaches a driver.
		env := [?]agent.Env_Entry{{"HOME", work}, {"PATH", "/usr/bin:/bin"}}
		claude := adapter.Launch{executable = executable, working_dir = work, env = env[:]}
		step.route = .Claude_Code
		out = adapter.run_claude_step(step, &auth, claude, limits, {}, cancel, a)
	case "foreign_codex":
		codex := adapter.Launch{executable = executable, working_dir = work, trusted_profile = true}
		step.route = .Codex
		out = adapter.run_codex_step(step, &auth, codex, limits, {}, cancel, a)
	case "foreign_protocol":
		// The generic and protocol entries cannot launch Cursor.
		out = adapter.run_protocol_step(step, &auth, limits, {}, cancel, a)
	case "protocol_grant":
		other, other_ok := adapter.authorize_protocol(identity(), .Cursor_Acp, executable, work, tmp, MODEL, a)
		assert(other_ok)
		defer adapter.free_protocol_authorization(&other, a)
		out = adapter.run_cursor_step(step, &other, launch, limits, {}, cancel, a)
	case "spawn_failure":
		missing, missing_ok := adapter.authorize_cursor(identity(), fmt.tprintf("%s-missing/launcher", tmp), work, home, tmp, MODEL, a)
		assert(missing_ok)
		defer adapter.free_cursor_authorization(&missing, a)
		launch.executable = missing.cursor.executable
		out = adapter.run_cursor_step(step, &missing, launch, limits, {}, cancel, a)
	case:
		out = adapter.run_cursor_step(step, &auth, launch, limits, {}, cancel, a)
	}
	defer adapter.free_step_outcome(&out, a)
	assert(auth.state == .Spent || scenario == "protocol_grant" || scenario == "spawn_failure")
	if out.reason == .None {
		assert(out.turn_completed && out.stop == .Completed && !out.cleanup_failed && !out.unknown_outcome)
		assert(len(out.result_text) > 0 && out.evidence == adapter.ALL_EVIDENCE)
	} else {
		assert(len(out.result_text) == 0)
		assert(out.usage == agent.Usage{})
		if scenario == "spawn_failure" {
			// One open attempt is counted before acquisition; with no held driver
			// there is no prompt and no close.
			assert(out.counts.opens == 1 && out.counts.prompts == 0 && out.counts.closes == 0)
		}
	}
	line(out)

	// A consumed grant cannot launch again, whatever the first outcome was.
	if scenario == "ok" {
		again := adapter.run_cursor_step(step_for(.Cursor, MODEL, prompt), &auth, launch, limits, {}, {}, a)
		defer adapter.free_step_outcome(&again, a)
		assert(again.reason == .Duplicate_Dispatch)
		assert(again.counts.opens == 0 && again.counts.prompts == 0 && again.counts.closes == 0)
		line(again)
	}
}
