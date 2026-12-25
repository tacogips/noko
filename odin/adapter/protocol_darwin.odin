#+build darwin
package adapter

// The five local protocol routes: Pi RPC through vendor/miko/pi_rpc and the
// Cursor, Kiro, OpenCode and Muse ACP profiles through vendor/miko/acp. Darwin
// only, like the shipped Miko drivers. Miko owns every wire and process
// mechanic: framing, command order, private HOME/TMP, abort, shutdown and reap.
// This file only maps one admitted plan to the one Miko driver it selects and
// composes it with agent.run_turn through run_step_core. It adds no vendor
// specific backend, retry, fallback or resubmission.
//
// Authority. The launcher, both directories and the single allowed model come
// from the typed Protocol_Grant inside the Authorization, never from the Step.
// The Step only has to agree with the grant byte for byte (plan.odin).

import "core:mem"
import agent "../../vendor/miko/agent"
import acp "../../vendor/miko/acp"
import pi_rpc "../../vendor/miko/pi_rpc"

PROTOCOL_GRACE_MS :: ACP_GRACE_MS
PROTOCOL_REAP_MS :: ACP_REAP_MS
PROTOCOL_MAX_TURN_MS :: ACP_MAX_TURN_MS

// Same rule as configure_acp_budget: hand Miko exactly what is left, and never
// a zero, which Miko would read as a fresh default.
@(private)
configure_pi_budget :: proc(ctx: rawptr, remaining: u64) {
	opts := (^pi_rpc.Options)(ctx)
	opts.turn_ms = clamp(remaining, 1, PROTOCOL_MAX_TURN_MS)
}

// Runs one authorized local protocol turn. `auth` must come from
// authorize_protocol and is consumed once, even when admission refuses. The
// caller still releases the grant with free_protocol_authorization and the
// result with free_step_outcome, both with `a`. A route that is not one of the
// five reaches Miko with no driver and is refused as Invalid_Driver.
run_protocol_step :: proc(
	step: Step,
	auth: ^Authorization,
	limits: Limits,
	sink: agent.Event_Sink,
	cancel: agent.Cancel,
	a: mem.Allocator,
) -> Step_Outcome {
	launch := Launch {
		executable   = auth.protocol.executable,
		working_dir  = auth.protocol.working_dir,
		scratch_root = auth.protocol.scratch_root,
	}
	_, kind, _ := protocol_vendor(step.route)
	// Options and the singleton model list live on this frame for the whole
	// synchronous run, as both drivers require. Pi gets no credential and no
	// tool grant; ACP gets the model grant as a scalar.
	models := [1]string{auth.protocol.model}
	// Exactly the tools Miko selects for the level; none when locked.
	read_tools := [4]string{"find", "grep", "ls", "read"}
	all_tools := [7]string{"bash", "edit", "find", "grep", "ls", "read", "write"}
	allowed: []string
	#partial switch step.access {
	case .ReadOnly:         allowed = read_tools[:]
	case .DangerFullAccess: allowed = all_tools[:]
	}
	pi_opts := pi_rpc.Options {
		executable      = auth.protocol.executable,
		working_dir     = auth.protocol.working_dir,
		scratch_root    = auth.protocol.scratch_root,
		allowed_models  = models[:],
		allowed_tools   = allowed,
		live_credential = false,
		turn_ms         = PROTOCOL_MAX_TURN_MS, // replaced by configure_pi_budget after admission
		grace_ms        = PROTOCOL_GRACE_MS,
		reap_ms         = PROTOCOL_REAP_MS,
	}
	acp_opts := acp.Options {
		wire_version = ACP_WIRE_VERSION, // Miko also negotiates a v1 peer down
		turn_ms      = PROTOCOL_MAX_TURN_MS, // replaced by configure_acp_budget after admission
		grace_ms     = PROTOCOL_GRACE_MS,
		reap_ms      = PROTOCOL_REAP_MS,
		model_grant  = auth.protocol.model,
		scratch_root = auth.protocol.scratch_root,
		literal_model = true,
	}
	driver: agent.Driver
	configure: proc(rawptr, u64)
	configure_ctx: rawptr
	switch kind {
	case .Pi_Rpc:
		driver = pi_rpc.driver(&pi_opts)
		configure = configure_pi_budget
		configure_ctx = &pi_opts
	case .Acp:
		driver = acp.driver(&acp_opts)
		configure = configure_acp_budget
		configure_ctx = &acp_opts
	case .None:
	}
	return run_step_core(
		agent.run_turn, driver, step, auth, launch, limits, limits.clock, sink, cancel, a,
		configure, configure_ctx, Entry.Protocol,
	)
}
