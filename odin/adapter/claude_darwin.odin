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
