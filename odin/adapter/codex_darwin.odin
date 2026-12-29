#+build darwin
package adapter

import "core:mem"
import agent "../../vendor/miko/agent"
import codex "../../vendor/miko/codex"

Codex_Steer :: codex.Steer_Hooks
Codex_Steer_Binding :: codex.Steer_Binding
Codex_Steer_Command :: codex.Steer_Command
Codex_Steer_Result :: codex.Steer_Result

@(private)
codex_backstop :: proc(remaining: u64) -> u64 {
 return min(remaining, u64(codex.MAX_TIME_MS) - 1000) + 1000
}

@(private)
configure_codex_backstop :: proc(ctx: rawptr, remaining: u64) {
 opts := (^codex.Options)(ctx)
 opts.startup_ms = codex_backstop(remaining)
 opts.turn_ms = opts.startup_ms
}

run_codex_step :: proc(
 step: Step, auth: ^Authorization, launch: Launch, limits: Limits,
 sink: agent.Event_Sink, cancel: agent.Cancel, a: mem.Allocator, steer: Codex_Steer = {},
) -> Step_Outcome {
 // The restricted profile asserts an executable that cannot run tools, so it
 // is offered to Miko only for a locked turn. Admission still requires the
 // host attestation at every level.
 opts := codex.Options{
  trusted_profile = launch.trusted_profile && step.access == .Locked,
  steer = steer,
 }
 driver := codex.driver(&opts)
 if step.route != .Codex { driver = {} }
 return run_step_core(agent.run_turn, driver, step, auth, launch, limits, limits.clock, sink, cancel, a, configure_codex_backstop, &opts)
}
