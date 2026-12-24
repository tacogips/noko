#+build darwin
package worker

import "core:mem"
import "core:time"
import policy ".."
import agent "../../../vendor/miko/agent"
import claude "../../../vendor/miko/claude"
import codex "../../../vendor/miko/codex"

// Progress contains metadata only. The callback must not retain its arguments.
Progress :: struct { ticket: policy.Ticket, ordinal: u32, kind: agent.Event_Kind, bytes: u64 }
Progress_Sink :: struct { ctx: rawptr, emit: proc(ctx: rawptr, record: Progress) -> bool }
Admission :: enum { Ok, Missing_Authority, Duplicate, Stale, Rejected }
Receipt :: struct {
 ticket: policy.Ticket,
 vendor: agent.Vendor,
 lifecycle: policy.Lifecycle,
 attempts: u32,
 unknown_outcome: bool,
 stop_class: policy.Stop_Class,
 output_valid, usage_valid: bool,
 usage: agent.Usage,
}
Outcome :: struct {
 admission: Admission,
 reason: policy.Reason,
 receipt: Receipt,
 text: string,
 approved, approved_present: bool,
}

release :: proc(out: ^Outcome, a: mem.Allocator) {
 if out == nil { return }
 agent.free_string(out.text, a)
 out^ = {}
}

// A receipt is evidence, not a reference to the authority used to produce it.
@(private)
receipt_lifecycle :: proc(state: policy.Lifecycle) -> policy.Lifecycle {
 snapshot := state
 snapshot.owner_grant = nil
 snapshot.owner_control = nil
 return snapshot
}

@(private)
Run :: struct {
 control: ^policy.Control,
 lifecycle: ^policy.Lifecycle,
 ticket: policy.Ticket,
 origin: time.Tick,
 sink: Progress_Sink,
 clock_ctx: rawptr,
 clock_read: proc(ctx: rawptr) -> u64,
}

@(private)
now_ms :: proc(r: ^Run) -> u64 {
 if r.clock_read != nil { return r.clock_read(r.clock_ctx) }
 // Integer nanoseconds only: a negative delta (clock regression before the
 // origin tick) saturates to the maximum, which deadline_remaining reports
 // as expiry, instead of the float conversion clamping it to zero.
 ns := time.duration_nanoseconds(time.tick_since(r.origin))
 if ns < 0 { return max(u64) }
 return u64(ns) / 1_000_000
}
@(private)
sample :: proc(r: ^Run) -> (u64, bool) {
 cause, accepted := policy.control_sample_flags(r.control, r.lifecycle, r.ticket)
 if !accepted || cause != .None { return 0, false }
 remaining, sampled_cause, ok := policy.control_sample(r.control, r.lifecycle, r.ticket, now_ms(r))
 return remaining, ok && sampled_cause == .None
}
@(private)
cancel_requested :: proc(ctx: rawptr) -> bool {
 r := (^Run)(ctx)
 _, ok := sample(r)
 return !ok
}
@(private)
emit :: proc(ctx: rawptr, event: agent.Event) -> bool {
 r := (^Run)(ctx)
 _, ok := sample(r)
 if !ok { return false }
 // Keep the accepted event set closed if Miko adds another event kind.
 // New kinds need an explicit policy decision before reaching the sink.
 invalid := true
 #partial switch event.kind {
 case .TextDelta, .ThinkingDelta, .ResponseSnapshot, .Warning, .Usage, .PermissionDenied:
  invalid = false
 }
 denied := event.kind == .PermissionDenied
 if !policy.lifecycle_observe(r.lifecycle, r.ticket, u64(len(event.text)), denied, invalid, false) { return false }
 if r.lifecycle.phase != .Running { return false }
 if r.sink.emit != nil {
  record := Progress{r.ticket, r.lifecycle.events, event.kind, u64(len(event.text))}
  if !r.sink.emit(r.sink.ctx, record) {
   _ = policy.lifecycle_stop(r.lifecycle, r.ticket, .Sink_Closed)
   return false
  }
 }
 _, ok = sample(r)
 return ok
}

@(private)
should_validate :: proc(cause: policy.Stop_Cause, attempts: u32, primary, close: agent.Error_Kind, terminal: policy.Stop_Class) -> bool {
 return cause == .None && attempts == 1 && primary == .None && close == .None && terminal == .End_Turn
}

@(private)
outcome_unknown :: proc(result: ^agent.Outcome) -> bool {
 return result.err.unknown_outcome || result.close_error.unknown_outcome
}

// Miko may recover internally from a failed allocation. Publication still requires
// a complete turn, so retain any allocation failure observed at this boundary.
@(private)
Allocation_Probe :: struct { backing: mem.Allocator, failed: bool }
@(private)
probe_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 probe := (^Allocation_Probe)(data)
 bytes, err := probe.backing.procedure(probe.backing.data, mode, size, alignment, old_memory, old_size, loc)
 if err == .Out_Of_Memory { probe.failed = true }
 return bytes, err
}

// execute is synchronous: all Miko callbacks and the driver have returned before
// the grant is spent and the receipt is exposed. Inputs and control remain live
// and immutable (except atomic cancellation flags) for the duration of the call.
execute :: proc(request: policy.Request, authority: policy.Policy, launcher: policy.Launcher, workspace: policy.Workspace, limits: policy.Limits, grant: ^policy.Grant, control: ^policy.Control, progress: Progress_Sink, a: mem.Allocator) -> (out: Outcome) {
 return execute_with_clock(request, authority, launcher, workspace, limits, grant, control, progress, a, nil, nil)
}

// The clock seam is private to this package; callers cannot replace the
// production monotonic clock or the closed driver selection.
@(private)
execute_with_clock :: proc(request: policy.Request, authority: policy.Policy, launcher: policy.Launcher, workspace: policy.Workspace, limits: policy.Limits, grant: ^policy.Grant, control: ^policy.Control, progress: Progress_Sink, a: mem.Allocator, clock_ctx: rawptr, clock_read: proc(ctx: rawptr) -> u64) -> (out: Outcome) {
 if grant == nil || control == nil || grant.state == .Invalid { out.admission = .Missing_Authority; return }
 if grant.state != .Fresh || control.started { out.admission = .Duplicate; return }
 ticket := policy.Ticket{request.attempt, control.ticket.serial}
 if ticket != control.ticket || grant.serial != ticket.serial || grant.route.request.attempt != ticket.attempt { out.admission = .Stale; return }
 route, why := policy.resolve(request, authority, launcher, workspace, limits)
 if why != .None { out.admission = .Rejected; out.reason = why; return }
 // This worker builds a locked session only. A request that admission accepts
 // at a tool level is refused here, never run locked without saying so.
 if request.permission != .Deny_All || request.access != .Locked {
  out.admission = .Rejected; out.reason = .Unsupported_Feature; return
 }
 state: policy.Lifecycle
 reservation := policy.controlled_begin(grant, &state, control, route, ticket.serial)
 if reservation != .Ok {
  out.admission = .Duplicate if reservation == .Duplicate else .Stale
  return
 }
 out.receipt.ticket = ticket
 out.receipt.vendor = route.vendor
 r := Run{control = control, lifecycle = &state, ticket = ticket, sink = progress, clock_ctx = clock_ctx, clock_read = clock_read}
 cause, accepted := policy.control_sample_flags(control, &state, ticket)
 assert(accepted)
 if cause != .None {
  finished := policy.grant_finish(grant, &state, ticket, {})
  assert(finished)
  out.receipt.lifecycle = receipt_lifecycle(state)
  return
 }
 r.origin = time.tick_now()
 started := policy.control_begin(control, &state, grant, ticket, now_ms(&r))
 assert(started)
 remaining, ok := sample(&r)
 if !ok {
  finished := policy.grant_finish(grant, &state, ticket, {})
  assert(finished)
  out.receipt.lifecycle = receipt_lifecycle(state)
  return
 }
 // Closed switch: no discovered or default driver can be used.
 co := codex.Options{trusted_profile = launcher.restricted_profile, startup_ms = remaining + 1000, turn_ms = remaining + 1000, settle_ms = 500, grace_ms = 500, reap_ms = 2000, max_frame_bytes = 1048576, max_session_bytes = 8388608}
 cl := claude.Options{timeout_ms = remaining + 1000, grace_ms = 500, reap_ms = 2000, max_frame_bytes = 1048576, max_turn_bytes = 8388608}
 driver: agent.Driver
 env: [2]agent.Env_Entry
 #partial switch route.vendor {
 case .ClaudeCode:
  driver = claude.driver(&cl); env = {{"HOME", workspace.home}, {"PATH", "/usr/bin:/bin"}}
 case .Codex:
  driver = codex.driver(&co); env = {{"HOME", workspace.home}, {"CODEX_HOME", workspace.codex_home}}
 case:
  _ = policy.lifecycle_stop(&state, ticket, .Protocol)
  finished := policy.grant_finish(grant, &state, ticket, {})
  assert(finished)
  out.receipt.lifecycle = receipt_lifecycle(state)
  return
 }
 config := agent.Session_Config{vendor = route.vendor, protocol_version = agent.AGENT_PROTOCOL_VERSION, model = request.model, working_dir = workspace.cwd, executable = launcher.executable, env = env[:], tool_policy = .NoTools, permissions = .None, retry = {max_attempts = 1}}
 if route.vendor == .Codex { config.effort = .Medium }
 input := agent.Turn_Input{prompt = request.prompt}
 if request.output == .Approved { input.output_schema_json = `{"type":"object","properties":{"approved":{"type":"boolean"}},"required":["approved"],"additionalProperties":false}` }
 remaining, ok = sample(&r)
 if !ok {
  finished := policy.grant_finish(grant, &state, ticket, {})
  assert(finished)
  out.receipt.lifecycle = receipt_lifecycle(state)
  return
 }
 co.startup_ms = remaining + 1000
 co.turn_ms = remaining + 1000
 cl.timeout_ms = remaining + 1000
 dispatched := policy.lifecycle_dispatch(&state, ticket)
 assert(dispatched)
 probe := Allocation_Probe{backing = a}
 checked_allocator := mem.Allocator{probe_allocation, &probe}
 result := agent.run_turn(driver, config, input, {ctx = &r, emit = emit}, {ctx = &r, requested = cancel_requested}, checked_allocator)
 defer agent.free_outcome(&result, a)
 _, _ = sample(&r)
 terminal := stop_class(result.result.stop_reason)
 checked: Result_Check
 // Parsing is fallible. Only perform it after the preceding evidence has
 // succeeded, so an allocator failure cannot mask a driver or cleanup error.
 if !probe.failed && should_validate(state.cause, result.attempts, result.err.kind, result.close_error.kind, terminal) {
  checked = validate_result(request.output, result.result.result_text, limits.result_bytes, checked_allocator)
 }
 if probe.failed { checked.out_of_memory = true }
 usage, usage_ok := policy.normalize_usage(result.result.usage)
 facts := policy.Finish_Facts{returned = true, attempts = result.attempts, primary = result.err.kind, close = result.close_error.kind, unknown_outcome = outcome_unknown(&result), stop_class = terminal, output_valid = checked.valid, result_out_of_memory = checked.out_of_memory, usage_valid = usage_ok, usage_present = card(usage.present) > 0}
 _, _ = sample(&r)
 finished := policy.grant_finish(grant, &state, ticket, facts)
 assert(finished)
 out.receipt.lifecycle = receipt_lifecycle(state)
 out.receipt.attempts = result.attempts
 out.receipt.unknown_outcome = facts.unknown_outcome
 out.receipt.stop_class = facts.stop_class
 out.receipt.output_valid = checked.valid
 out.receipt.usage_valid = usage_ok
 if state.published {
  out.receipt.usage = usage
  if request.output == .Text { out.text = result.result.result_text; result.result.result_text = "" } else { out.approved = checked.approved; out.approved_present = checked.approved_present }
 }
 return
}
