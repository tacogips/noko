#+build darwin
package adapter

// The Antigravity (agy) ACP path. Darwin only, like the shipped Miko driver.
// Miko owns ACP framing, model negotiation, the private HOME/TMP/TMPDIR, the
// single `agy acp` process and its bounded shutdown. This file only builds the
// fixed options for one synchronous run and composes acp.driver with
// agent.run_turn through run_step_core, with the ACP admission rules enabled.

import "core:mem"
import agent "../../vendor/miko/agent"
import acp "../../vendor/miko/acp"

ACP_WIRE_VERSION :: 2 // Miko also negotiates a v1 peer down
ACP_GRACE_MS :: 500
ACP_REAP_MS :: 2000
ACP_MAX_TURN_MS :: 86_400_000

// Miko measures its turn budget from open. Hand it exactly what is left of the
// adapter deadline so that negotiation and generation share one budget. A zero
// remainder is never passed through as zero, because Miko reads zero as a fresh
// default; the adapter's own cancel poll has already latched the deadline then.
@(private)
configure_acp_budget :: proc(ctx: rawptr, remaining: u64) {
	opts := (^acp.Options)(ctx)
	opts.turn_ms = clamp(remaining, 1, ACP_MAX_TURN_MS)
}

// Runs one authorized worker step through agy. `auth` must come from
// authorize_antigravity. The grant is passed to Miko as a scalar, so the model
// that is selected is exactly the grant and nothing the step authored.
run_antigravity_step :: proc(
	step: Step,
	auth: ^Authorization,
	launch: Launch,
	limits: Limits,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> Step_Outcome {
	opts := acp.Options {
		wire_version = ACP_WIRE_VERSION,
		turn_ms      = ACP_MAX_TURN_MS, // replaced by configure_acp_budget after admission
		grace_ms     = ACP_GRACE_MS,
		reap_ms      = ACP_REAP_MS,
		model_grant  = auth.model_grant,
		scratch_root = launch.scratch_root,
		literal_model = true,
	}
	// Every Miko allocation, including its output table, comes from `a` and is
	// released by Miko or by free_step_outcome. The context is left untouched.
	driver := acp.driver(&opts)
	if step.route != .Antigravity {
		driver = {}
	}
	return run_step_core(
		agent.run_turn, driver, step, auth, launch, limits, limits.clock, sink, cancel, a,
		configure_acp_budget, &opts, Entry.Antigravity,
	)
}
