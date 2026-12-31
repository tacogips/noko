#+build darwin
package adapter

// The concrete Claude Code path (design.md section 4). Darwin only, like the
// shipped Miko driver. Options live on this stack frame for the whole
// synchronous run, as claude.driver requires.

import "core:mem"
import agent "../../vendor/miko/agent"
import claude "../../vendor/miko/claude"

CLAUDE_FRAME_BYTES :: 8_388_608
CLAUDE_TURN_BYTES :: 67_108_864 // Miko's maximum: a memory backstop (review R5)
CLAUDE_BACKSTOP_MS :: 1000

// Runs one authorized worker step through the real Claude Code driver. The
// adapter deadline is the authority. The driver timeout fires one second later
// as a backstop, and step 3 of design.md section 7 then still reports Timed_Out.
run_claude_step :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> Step_Outcome {
	resolved, _ := resolve_limits(limits) // invalid limits are refused by admission
	opts := claude.Options {
		timeout_ms      = min(resolved.deadline_ms, MAX_DEADLINE_MS) + CLAUDE_BACKSTOP_MS,
		max_frame_bytes = CLAUDE_FRAME_BYTES,
		max_turn_bytes  = CLAUDE_TURN_BYTES,
	}
	driver := claude.driver(&opts)
	if step.route != .Claude_Code { driver = {} }
	return run_step(driver, step, auth, launch, limits, Clock{}, sink, cancel, a)
}

// A catalog call opts in to a persistent Claude turn. Only its worker sees the
// bounded continuation identifier and receives the successful event.
run_claude_call :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	cancel: agent.Cancel,
	a: mem.Allocator,
	resume_id: string,
	event: ^Call_Vendor_Event,
) -> Step_Outcome {
	if step.route != .Claude_Code || event == nil {
		return {reason=.Contract_Violation,category=reason_category(.Contract_Violation)}
	}
	resolved, _ := resolve_limits(limits)
	opts := claude.Options{
		timeout_ms = min(resolved.deadline_ms,MAX_DEADLINE_MS)+CLAUDE_BACKSTOP_MS,
		max_frame_bytes = CLAUDE_FRAME_BYTES,
		max_turn_bytes = CLAUDE_TURN_BYTES,
		conversation = {.Create if resume_id == "" else .Resume,resume_id},
	}
	return run_step_core(agent.run_turn,claude.driver(&opts),step,auth,launch,limits,Clock{},agent.Event_Sink{},cancel,a,
		vendor_event=event)
}
