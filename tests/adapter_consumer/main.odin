// An external, offline consumer of the two Noko packages. The first three
// arguments after argv[0] are supplied by the trusted test harness only.
package main

import "core:fmt"
import "core:os"
import "core:mem"
import adapter "../../odin/adapter"
import cli "../../odin/cliargs"
import agent "../../vendor/miko/agent"

cancelled :: proc(_: rawptr) -> bool { return true }

Reentry :: struct {
	auth: ^adapter.Authorization,
	step: adapter.Step,
	launch: adapter.Launch,
	seen: adapter.Auth_State,
	attempted: bool,
	reason: adapter.Reason,
}

cancel_reentrant :: proc(ctx: rawptr) -> bool {
	r := (^Reentry)(ctx)
	if r.attempted {
		return true
	}
	r.attempted = true
	r.seen = r.auth.state
	nested := adapter.run_claude_step(r.step, r.auth, r.launch, {}, {}, {}, context.allocator)
	defer adapter.free_step_outcome(&nested, context.allocator)
	r.reason = nested.reason
	return true
}

clock_reentrant :: proc(ctx: rawptr) -> u64 {
	cancel_reentrant(ctx)
	return 7
}

// Model a provider that reports successful work despite already seeing the
// cancellation poll. A timed-out operation must retain the completion evidence.
script_clock :: proc(ctx: rawptr) -> u64 {
	return (^agent.Script)(ctx).elapsed_ms
}

late_prompt :: proc(
	handle: rawptr, _: agent.Turn_Input, _: u32, _: agent.Event_Sink,
	cancel: agent.Cancel, _: mem.Allocator,
) -> (result: agent.Turn_Result, err: agent.Agent_Error) {
	script := (^agent.Script)(handle)
	script.elapsed_ms = 100
	assert(cancel.requested(cancel.ctx))
	return {result_text = "too late", stop_reason = "end_turn"}, {}
}

main :: proc() {
	assert(len(os.args) >= 4)
	scenario, executable, cwd := os.args[1], os.args[2], os.args[3]
	// Both remote forms are known so conflicting targets are caught. This
	// particular host only has authority over a local, tool-free step.
	parsed := cli.parse(os.args[4:], {remote = {.Named, .All}}, nil)
	if parsed.outcome != .Dispatch {
		fmt.println(parsed.outcome)
		return
	}
	if parsed.target != .Local || !parsed.has_terminator || len(parsed.rest) != 1 {
		fmt.println("NotLocalPrompt")
		return
	}
	step := adapter.Step{
		identity = {"run-1", "extract", "worker", 1},
		route = .Claude_Code,
		permission = .Deny_All,
		prompt = parsed.rest[0],
	}
	auth := adapter.authorize(step.identity, step.route, .Deny_All)
	if scenario == "tools" {
		step.tools = .WebSearch
	}
	env := [?]agent.Env_Entry{{"HOME", cwd}, {"PATH", "/usr/bin:/bin"}}
	launch := adapter.Launch{executable = executable, working_dir = cwd, env = env[:]}
	cancel := agent.Cancel{}
	r := Reentry{auth = &auth, step = step, launch = launch}
	if scenario == "reentrant" {
		cancel = agent.Cancel{ctx = &r, requested = cancel_reentrant}
	}
	if scenario == "cancel" {
		cancel.requested = cancelled
	}
	a := context.allocator
	out: adapter.Step_Outcome
	if scenario == "late" {
		script: agent.Script
		d := agent.scripted_driver(&script)
		d.prompt = late_prompt
		clock := adapter.Clock{ctx = &script, now_ms = script_clock}
		out = adapter.run_step(d, step, &auth, launch, {deadline_ms = 100}, clock, {}, cancel, a)
		assert(out.turn_completed && !out.retry_safe && !out.cleanup_failed)
	} else if scenario == "clock" {
		// The outer driver cannot launch a child. Any observed process must
		// have come from the reentrant callback with the same authorization.
		steps := [?]agent.Script_Step{
			{kind = .Finish, result = {result_text = "確認済み", stop_reason = "end_turn"}},
		}
		script := agent.Script{steps = steps[:]}
		clock := adapter.Clock{ctx = &r, now_ms = clock_reentrant}
		out = adapter.run_step(agent.scripted_driver(&script), step, &auth, launch, {}, clock, {}, cancel, a)
	} else {
		out = adapter.run_claude_step(step, &auth, launch, {deadline_ms = 5000}, {}, cancel, a)
	}
	defer adapter.free_step_outcome(&out, a)
	assert(auth.state == .Spent)
	if scenario == "reentrant" || scenario == "clock" {
		assert(r.attempted)
		fmt.println(r.seen, r.reason)
	}
	if out.reason == .None {
		assert(out.result_text == "確認済み" && out.turn_completed && out.stop == .Completed)
		assert(!out.cleanup_failed && !out.unknown_outcome)
	} else {
		assert(len(out.result_text) == 0)
	}
	// The second call deliberately reuses the spent authorization. A failed
	// first call cannot be turned into a second process by clearing its flags.
	step.tools = .NoTools
	again := adapter.run_claude_step(step, &auth, launch, {}, {}, {}, a)
	defer adapter.free_step_outcome(&again, a)
	assert(again.reason == .Duplicate_Dispatch)
	assert(again.counts.opens == 0 && again.counts.prompts == 0 && again.counts.closes == 0)
	fmt.println(out.reason, out.counts.opens, out.counts.prompts, out.counts.closes)
}
