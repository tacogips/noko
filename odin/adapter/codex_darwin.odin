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
 return run_codex(step, auth, launch, limits, sink, cancel, a, steer, nil)
}

// The watched worker gets a copied class alongside the owned outcome. Only
// this route can arm the observer on the private driver constructed here.
run_codex_watched_step :: proc(
 step: Step, auth: ^Authorization, launch: Launch, limits: Limits,
 sink: agent.Event_Sink, cancel: agent.Cancel, a: mem.Allocator, steer: Codex_Steer,
) -> (Step_Outcome, Watch_Interruption) {
 receipt: Watch_Interruption
 out := run_codex(step, auth, launch, limits, sink, cancel, a, steer, &receipt)
 return out, receipt
}

@(private = "file")
observe_codex_interruption :: proc(handle: rawptr) -> Watch_Interruption {
 if codex.observe_interruption(handle) == .Interrupted_No_Tools {return .Interrupted_No_Tools}
 return .Unavailable
}

@(private = "file")
run_codex :: proc(
 step: Step, auth: ^Authorization, launch: Launch, limits: Limits,
 sink: agent.Event_Sink, cancel: agent.Cancel, a: mem.Allocator, steer: Codex_Steer,
 receipt: ^Watch_Interruption,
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
 hook: Interruption_Hook
 if receipt != nil && step.route == .Codex {
  hook = {driver, observe_codex_interruption}
 }
 return run_step_core(agent.run_turn, driver, step, auth, launch, limits, limits.clock, sink, cancel, a,
                      configure_codex_backstop, &opts, interruption_hook = hook, interruption = receipt)
}
