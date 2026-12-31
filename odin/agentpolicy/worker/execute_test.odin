#+test
#+build darwin
package worker

import "core:strings"
import "core:sync"
import "core:testing"
import "core:mem"
import "core:time"
import agent "../../../vendor/miko/agent"
import policy ".."

@(test)
worker_preserves_uncertainty_from_both_errors :: proc(t: ^testing.T) {
 result: agent.Outcome
 testing.expect(t, !outcome_unknown(&result))
 result.err.unknown_outcome = true
 testing.expect(t, outcome_unknown(&result))
 result.err.unknown_outcome = false
 result.close_error.unknown_outcome = true
 testing.expect(t, outcome_unknown(&result))
 result.err.unknown_outcome = true
 testing.expect(t, outcome_unknown(&result))
}

fixture :: proc() -> (r: policy.Request, p: policy.Policy, l: policy.Launcher, w: policy.Workspace, limits: policy.Limits) {
 limits = {10000, 4096, 1024, 10}
 r = {attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l = {id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/nonexistent-agentpolicy-fixture", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w = {id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p = {consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 return
}

// An oversized final prompt must be rejected before reserving authority or
// sampling the clock, even when the caller's policy contains that same prompt.
@(test)
worker_oversized_prompt_does_not_reserve :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 before_grant := g
 control := policy.Control{ticket = {r.attempt, 42}}
 before_control := control
 prompt: [65537]u8
 for &b in prompt { b = 'a' }
 r.prompt = string(prompt[:])
 p.request = r
 clock := Test_Clock{first = 100}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
 defer release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Rejected)
 testing.expect_value(t, out.reason, .Invalid_Input)
 testing.expect(t, g == before_grant && control == before_control && clock.calls == 0)
 testing.expect(t, out.receipt.attempts == 0 && !out.receipt.lifecycle.charged && out.text == "")
}

@(test)
worker_revocation_spends_without_dispatch :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 policy.control_cancel(&control)
 policy.control_revoke(&control)
 out := execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer release(&out, context.allocator)
 testing.expect(t, out.admission == .Ok && g.state == .Spent)
 testing.expect(t, out.receipt.lifecycle.phase == .Done && out.receipt.lifecycle.cause == .Revoked)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect(t, !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.text == "")
 again := execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 testing.expect(t, again.admission == .Duplicate)
}

@(test)
worker_preexisting_revocation_skips_initial_clock :: proc(t: ^testing.T) {
 for index in 0..<2 {
 r, p, l, w, limits := fixture()
 route, _ := policy.resolve(r, p, l, w, limits)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 if index == 1 { policy.control_cancel(&control) }
 policy.control_revoke(&control)
 clock := Test_Clock{first = 100}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
 defer release(&out, context.allocator)
 testing.expect(t, out.admission == .Ok && clock.calls == 0 && g.state == .Spent)
 testing.expect(t, out.receipt.lifecycle.phase == .Done && out.receipt.lifecycle.cause == .Revoked)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect(t, !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.text == "")
 }
}

@(test)
worker_preexisting_cancellation_skips_initial_clock :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 policy.control_cancel(&control)
 clock := Test_Clock{first = 100}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
 defer release(&out, context.allocator)
 testing.expect(t, out.admission == .Ok && clock.calls == 0 && g.state == .Spent)
 testing.expect(t, out.receipt.lifecycle.phase == .Done && out.receipt.lifecycle.cause == .Cancelled)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect(t, !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.text == "")
}

@(test)
worker_reused_control_preserves_fresh_grant :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, _ := policy.resolve(r, p, l, w, limits)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}, started = true}
 before := control
 out := execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer release(&out, context.allocator)
 testing.expect(t, out.admission == .Duplicate && g.state == .Fresh && control == before)
 testing.expect(t, out.receipt.ticket.serial == 0 && out.text == "")
}

// A control already used by another attempt is rejected before resolving or
// inspecting the new request, and cannot consume the fresh grant.
@(test)
worker_reused_control_precedes_invalid_request :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}, started = true}
 before := control
 r.model = ""
 clock := Test_Clock{first = 100}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
 defer release(&out, context.allocator)
 testing.expect(t, out.admission == .Duplicate && g.state == .Fresh && control == before)
 testing.expect(t, clock.calls == 0 && out.receipt.ticket.serial == 0 && out.text == "")
}

// A used control also wins over a stale ticket. The original grant must still
// be usable by its owner after the rejected call.
@(test)
worker_reused_stale_control_preserves_original_authority :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 original := g
 control := policy.Control{ticket = {r.attempt, 43}, started = true}
 before := control
 invalid := r
 invalid.model = ""
 clock := Test_Clock{first = 100}
 out := execute_with_clock(invalid, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
 defer release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Duplicate)
 testing.expect(t, g == original && control == before && clock.calls == 0)
 testing.expect(t, out.receipt.attempts == 0 && !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.text == "")
 fresh := policy.Control{ticket = {r.attempt, 42}}
 policy.control_cancel(&fresh)
 owner := execute_with_clock(r, p, l, w, limits, &g, &fresh, {}, context.allocator, &clock, test_clock_read)
 defer release(&owner, context.allocator)
 testing.expect(t, owner.admission == .Ok && g.state == .Spent && clock.calls == 0)
 testing.expect(t, owner.receipt.lifecycle.cause == .Cancelled && !owner.receipt.lifecycle.charged && !owner.receipt.lifecycle.published)
}

@(test)
worker_stale_binding_preserves_grant :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, _ := policy.resolve(r, p, l, w, limits)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 altered := p; altered.revision += 1
 out := execute(r, altered, l, w, limits, &g, &control, {}, context.allocator)
 testing.expect(t, out.admission == .Stale && g.state == .Fresh && !control.started)
}

// Even a self-consistent replacement request and authority must not use the
// grant issued for the original request. The original owner can still stop it.
@(test)
worker_substituted_request_preserves_original_grant :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 before := control
 replacement := r
 replacement.prompt = "different prompt"
 replacement_policy := p
 replacement_policy.request = replacement
 clock := Test_Clock{first = 100}
 out := execute_with_clock(replacement, replacement_policy, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
 defer release(&out, context.allocator)
 testing.expect(t, out.admission == .Stale && g.state == .Fresh && control == before)
 testing.expect(t, clock.calls == 0 && out.receipt.ticket.serial == 0 && out.text == "")
 policy.control_cancel(&control)
 original := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
 defer release(&original, context.allocator)
 testing.expect(t, original.admission == .Ok && g.state == .Spent && clock.calls == 0)
 testing.expect(t, original.receipt.lifecycle.cause == .Cancelled && !original.receipt.lifecycle.charged)
}

// A separately valid launcher or workspace cannot borrow an issued grant.
@(test)
worker_substituted_host_binding_preserves_original_grant :: proc(t: ^testing.T) {
 for scenario in 0..<6 {
  r, p, l, w, limits := fixture()
  if scenario == 3 {
   w.cwd, w.home, w.codex_home = "/work/base", "/work/base/home", "/work/base/codex"
   p.cwd, p.home, p.codex_home = w.cwd, w.home, w.codex_home
  }
  route, why := policy.resolve(r, p, l, w, limits)
  testing.expect_value(t, why, policy.Reason.None)
  alternative_p, alternative_l, alternative_w := p, l, w
  switch scenario {
  case 0:
   alternative_l.executable = "/bin/another-agentpolicy-fixture"
   alternative_p.executable = alternative_l.executable
  case 1:
   alternative_l.revision += 1
   alternative_p.launcher_revision = alternative_l.revision
  case 2:
   alternative_w.revision += 1
   alternative_p.workspace_revision = alternative_w.revision
  case 3:
   alternative_w.cwd = "/work"
   alternative_p.cwd = alternative_w.cwd
  case 4:
   alternative_w.home = "/work/other-home"
   alternative_p.home = alternative_w.home
  case 5:
   alternative_w.codex_home = "/work/other-codex"
   alternative_p.codex_home = alternative_w.codex_home
  }
  _, alternate_reason := policy.resolve(r, alternative_p, alternative_l, alternative_w, limits)
  testing.expect_value(t, alternate_reason, policy.Reason.None)
  g: policy.Grant
  testing.expect_value(t, policy.grant_issue(&g, route, 42), policy.Grant_Result.Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  before_g, before_control := g, control
  clock := Test_Clock{first = 100}
  out := execute_with_clock(r, alternative_p, alternative_l, alternative_w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
  defer release(&out, context.allocator)
  testing.expect(t, out.admission == .Stale && g == before_g && control == before_control)
  testing.expect(t, clock.calls == 0 && out.receipt.ticket.serial == 0 && out.text == "")
  policy.control_cancel(&control)
  original := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
  defer release(&original, context.allocator)
  testing.expect(t, original.admission == .Ok && g.state == .Spent && clock.calls == 0)
  testing.expect(t, original.receipt.lifecycle.cause == .Cancelled && !original.receipt.lifecycle.charged)
 }
}

// Each independently valid, narrower limit belongs to a different grant.
@(test)
worker_substituted_limits_preserve_original_authority :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, policy.Reason.None)
 for field in 0..<4 {
  narrower := limits
  switch field {
  case 0: narrower.deadline_ms -= 1
  case 1: narrower.result_bytes -= 1
  case 2: narrower.stream_bytes -= 1
  case 3: narrower.events -= 1
  }
  _, alternate_reason := policy.resolve(r, p, l, w, narrower)
  testing.expect_value(t, alternate_reason, policy.Reason.None)
  g: policy.Grant
  testing.expect_value(t, policy.grant_issue(&g, route, 42), policy.Grant_Result.Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  before_g, before_control := g, control
  clock := Test_Clock{first = 100}
  out := execute_with_clock(r, p, l, w, narrower, &g, &control, {}, context.allocator, &clock, test_clock_read)
  defer release(&out, context.allocator)
  testing.expect(t, out.admission == .Stale && g == before_g && control == before_control)
  testing.expect(t, clock.calls == 0 && out.receipt.ticket.serial == 0 && out.text == "")
  policy.control_cancel(&control)
  original := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
  defer release(&original, context.allocator)
  testing.expect(t, original.admission == .Ok && g.state == .Spent && clock.calls == 0)
  testing.expect(t, original.receipt.lifecycle.cause == .Cancelled && !original.receipt.lifecycle.charged && !original.receipt.lifecycle.published)
 }
}

@(test)
worker_failed_driver_settles_without_output :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, _ := policy.resolve(r, p, l, w, limits)
 g: policy.Grant
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 defer release(&out, context.allocator)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.phase == .Done)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
 testing.expect(t, out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.receipt.lifecycle.unresolved)
 testing.expect(t, out.receipt.lifecycle.verdict != .Ok && out.text == "")
}

Progress_Recorder :: struct { calls: int, last: Progress, accept: bool }
record_progress :: proc(ctx: rawptr, record: Progress) -> bool {
 recorder := (^Progress_Recorder)(ctx)
 recorder.calls += 1
 recorder.last = record
 return recorder.accept
}

cancel_during_progress :: proc(ctx: rawptr, record: Progress) -> bool {
 control := (^policy.Control)(ctx)
 _ = record
 policy.control_cancel(control)
 return true
}

revoke_during_progress :: proc(ctx: rawptr, record: Progress) -> bool {
 control := (^policy.Control)(ctx)
 _ = record
 policy.control_revoke(control)
 return true
}

// A sink can withdraw authority and reject the same delivery. Its rejection
// is the first accepted stop; later samples must preserve that cause.
Reject_And_Revoke :: struct { control: ^policy.Control, calls: int }
reject_and_revoke_progress :: proc(ctx: rawptr, record: Progress) -> bool {
 _ = record
 sink := (^Reject_And_Revoke)(ctx)
 sink.calls += 1
 policy.control_revoke(sink.control)
 return false
}

@(test)
worker_sink_rejection_latches_before_revocation :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 state: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 sink := Reject_And_Revoke{control = &control}
 run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &sink, emit = reject_and_revoke_progress}}
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "ok"}))
 testing.expect(t, state.phase == .Stopping && state.cause == .Sink_Closed && state.events == 1 && state.bytes == 2)
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "late"}))
 testing.expect(t, sink.calls == 1 && state.cause == .Sink_Closed && state.events == 1 && state.bytes == 2)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, {returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && state.verdict == .Stopped && !state.published && state.unresolved)
}

@(test)
worker_progress_resamples_revocation_after_sink :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 state: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &control, emit = revoke_during_progress}}
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "ok"}))
 testing.expect(t, state.phase == .Stopping && state.cause == .Revoked && state.events == 1 && state.bytes == 2)
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "late"}))
 testing.expect(t, state.cause == .Revoked && state.events == 1 && state.bytes == 2)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, {returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && state.charged && !state.published && state.unresolved)
}

@(test)
worker_progress_resamples_cancellation_after_sink :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 state: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &control, emit = cancel_during_progress}}
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "ok"}))
 testing.expect(t, state.phase == .Stopping && state.cause == .Cancelled && state.events == 1 && state.bytes == 2)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, {returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && !state.published && state.unresolved)
}

@(test)
worker_expired_deadline_suppresses_progress :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 state: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 100))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 clock := Test_Clock{first = 100 + limits.deadline_ms, next = 100 + limits.deadline_ms}
 recorder := Progress_Recorder{accept = true}
 run := Run{control = &control, lifecycle = &state, ticket = ticket, clock_ctx = &clock, clock_read = test_clock_read, sink = {ctx = &recorder, emit = record_progress}}
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "secret"}))
 testing.expect(t, clock.calls == 1 && recorder.calls == 0 && state.events == 0 && state.bytes == 0)
 testing.expect(t, state.phase == .Stopping && state.cause == .Timeout)
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "late"}))
 testing.expect(t, clock.calls == 1 && recorder.calls == 0 && state.events == 0 && state.bytes == 0)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, {returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && state.charged && !state.published && state.unresolved)
}

@(test)
worker_progress_resamples_deadline_after_sink :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 state: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 100))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 clock := Test_Clock{first = 100, next = 100 + limits.deadline_ms}
 recorder := Progress_Recorder{accept = true}
 run := Run{control = &control, lifecycle = &state, ticket = ticket, clock_ctx = &clock, clock_read = test_clock_read, sink = {ctx = &recorder, emit = record_progress}}
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "ok"}))
 testing.expect(t, clock.calls == 2 && recorder.calls == 1 && state.events == 1 && state.bytes == 2)
 testing.expect(t, state.phase == .Stopping && state.cause == .Timeout)
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "late"}))
 testing.expect(t, clock.calls == 2 && recorder.calls == 1 && state.events == 1)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, {returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && state.charged && !state.published && state.unresolved)
}

@(test)
worker_reviewed_progress_kinds_are_forwarded :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 state: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 100))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 clock := Test_Clock{first = 100, next = 100}
 recorder := Progress_Recorder{accept = true}
 run := Run{control = &control, lifecycle = &state, ticket = ticket, clock_ctx = &clock, clock_read = test_clock_read, sink = {ctx = &recorder, emit = record_progress}}
 kinds := [?]agent.Event_Kind{.TextDelta, .ThinkingDelta, .ResponseSnapshot, .Warning, .Usage}
 for kind, i in kinds {
  testing.expect(t, emit(&run, agent.Event{kind = kind, text = "abc"}))
  testing.expect(t, recorder.calls == i + 1 && recorder.last.ticket == ticket && recorder.last.ordinal == u32(i + 1) && recorder.last.kind == kind && recorder.last.bytes == 3)
  testing.expect(t, state.phase == .Running && state.events == u32(i + 1) && state.bytes == u64(3 * (i + 1)))
 }
 testing.expect(t, !emit(&run, agent.Event{kind = .PermissionDenied, text = "secret"}))
 testing.expect(t, recorder.calls == len(kinds) && state.events == u32(len(kinds)) && state.bytes == u64(3 * len(kinds)) && state.cause == .Permission_Denied)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, {returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && !state.published && state.unresolved)
}

@(test)
worker_progress_stops_and_does_not_forward_denial :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 for scenario in 0..<5 {
  g: policy.Grant
  state: policy.Lifecycle
  control := policy.Control{ticket = ticket}
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
  testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
  testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
  recorder := Progress_Recorder{accept = scenario != 1}
  run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &recorder, emit = record_progress}}
  if scenario == 4 {
   testing.expect(t, emit(&run, agent.Event{kind = .TextDelta, text = "ok"}))
   testing.expect(t, !emit(&run, agent.Event{kind = agent.Event_Kind(255), text = "secret"}))
   testing.expect(t, recorder.calls == 1 && recorder.last.ordinal == 1 && recorder.last.bytes == 2)
   testing.expect(t, state.events == 1 && state.bytes == 2 && state.cause == .Protocol)
  } else if scenario == 3 {
   testing.expect(t, !emit(&run, agent.Event{kind = agent.Event_Kind(255), text = "secret"}))
   testing.expect(t, recorder.calls == 0 && state.events == 0 && state.bytes == 0 && state.cause == .Protocol)
  } else if scenario == 2 {
   testing.expect(t, !emit(&run, agent.Event{kind = .PermissionDenied, text = "secret"}))
   testing.expect(t, recorder.calls == 0 && state.events == 0 && state.cause == .Permission_Denied)
  } else {
   ok := emit(&run, agent.Event{kind = .TextDelta, text = "secret"})
   testing.expect(t, recorder.calls == 1 && recorder.last.ticket == ticket && recorder.last.ordinal == 1 && recorder.last.kind == .TextDelta && recorder.last.bytes == 6)
   testing.expect(t, state.events == 1 && state.bytes == 6)
   if scenario == 0 {
    testing.expect(t, ok && state.phase == .Running)
    policy.control_cancel(&control)
    testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "ignored"}))
    testing.expect(t, state.cause == .Cancelled && recorder.calls == 1 && state.events == 1)
   } else {
    testing.expect(t, !ok && state.cause == .Sink_Closed && state.phase == .Stopping)
    testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "ignored"}) && recorder.calls == 1)
   }
  }
  testing.expect(t, policy.grant_finish(&g, &state, ticket, policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
  testing.expect(t, g.state == .Spent && !state.published && state.unresolved)
  if scenario == 3 || scenario == 4 { testing.expect(t, state.cause == .Protocol) }
 }
}

@(test)
worker_progress_limits_stop_before_forwarding :: proc(t: ^testing.T) {
 for scenario in 0..<2 {
  r, p, l, w, limits := fixture()
  limits.events = 2
  limits.stream_bytes = 3
  limits.result_bytes = 3

  p.ceilings = limits; l.ceilings = limits; w.ceilings = limits
  route, why := policy.resolve(r, p, l, w, limits)
  testing.expect(t, why == .None)
  ticket := policy.Ticket{r.attempt, 42}
  g: policy.Grant
  state: policy.Lifecycle
  control := policy.Control{ticket = ticket}
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
  testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
  testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
  recorder := Progress_Recorder{accept = true}
  run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &recorder, emit = record_progress}}
  testing.expect(t, emit(&run, agent.Event{kind = .TextDelta, text = "ab"}))
  if scenario == 0 {
   testing.expect(t, emit(&run, agent.Event{kind = .TextDelta, text = "c"}))
   testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = ""}))
   testing.expect(t, recorder.calls == 2 && state.events == 2 && state.bytes == 3)
  } else {
   testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "cd"}))
   testing.expect(t, recorder.calls == 1 && state.events == 1 && state.bytes == 2)
  }
  testing.expect(t, state.phase == .Stopping && state.cause == .Limit)
  testing.expect(t, policy.grant_finish(&g, &state, ticket, policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
  testing.expect(t, g.state == .Spent && !state.published && state.unresolved)
 }
}

@(test)
worker_validation_waits_for_prior_evidence :: proc(t: ^testing.T) {
 testing.expect(t, should_validate(.None, 1, .None, .None, .End_Turn))
 testing.expect(t, !should_validate(.Cancelled, 1, .None, .None, .End_Turn))
 testing.expect(t, !should_validate(.None, 2, .None, .None, .End_Turn))
 testing.expect(t, !should_validate(.None, 1, .Process, .None, .End_Turn))
 testing.expect(t, !should_validate(.None, 1, .None, .Process, .End_Turn))
 testing.expect(t, !should_validate(.None, 1, .None, .None, .Refusal))
}

Test_Clock :: struct { calls: u32, first, next: u64 }
test_clock_read :: proc(ctx: rawptr) -> u64 {
 clock := (^Test_Clock)(ctx)
 clock.calls += 1
 return clock.first if clock.calls == 1 else clock.next
}

Cancelling_Clock :: struct { control: ^policy.Control, calls: int, now: u64 }
cancelling_clock_read :: proc(ctx: rawptr) -> u64 {
 clock := (^Cancelling_Clock)(ctx)
 clock.calls += 1
 policy.control_cancel(clock.control)
 return clock.now
}

// Cancellation must win over expiry both when already set and when the
// clock callback sets it before returning an expired timestamp.
@(test)
worker_cancellation_precedes_clock_expiry :: proc(t: ^testing.T) {
 cases := [2]bool{false, true}
 for during_clock in cases {
  r, p, l, w, limits := fixture()
  route, why := policy.resolve(r, p, l, w, limits)
  testing.expect_value(t, why, .None)
  g: policy.Grant
  testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
  ticket := policy.Ticket{r.attempt, 42}
  control := policy.Control{ticket = ticket}
  state: policy.Lifecycle
  testing.expect_value(t, policy.controlled_begin(&g, &state, &control, route, 42), .Ok)
  testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 100))
  if !during_clock { policy.control_cancel(&control) }
  clock := Cancelling_Clock{control = &control, now = 100 + limits.deadline_ms}
  run := Run{control = &control, lifecycle = &state, ticket = ticket, clock_ctx = &clock, clock_read = cancelling_clock_read}
  _, ok := sample(&run)
  testing.expect(t, !ok && state.cause == .Cancelled)
  testing.expect_value(t, clock.calls, 1 if during_clock else 0)
  testing.expect(t, policy.grant_finish(&g, &state, ticket, {}))
  testing.expect(t, g.state == .Spent && !state.charged && !state.published)
 }
}

@(test)
worker_samples_revocation_before_clock_callback :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 ticket := policy.Ticket{r.attempt, 42}
 control := policy.Control{ticket = ticket}
 state: policy.Lifecycle
 testing.expect_value(t, policy.controlled_begin(&g, &state, &control, route, 42), .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 100))
 policy.control_cancel(&control)
 policy.control_revoke(&control)
 clock := Test_Clock{first = 100 + limits.deadline_ms}
 run := Run{control = &control, lifecycle = &state, ticket = ticket, clock_ctx = &clock, clock_read = test_clock_read}
 _, ok := sample(&run)
 testing.expect(t, !ok && clock.calls == 0 && state.cause == .Revoked)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, {}))
 testing.expect(t, g.state == .Spent && !state.charged && !state.published)
}

@(test)
worker_deadline_and_regression_stop_before_dispatch :: proc(t: ^testing.T) {
 cases := [2]bool{false, true}
 for regression in cases {
  r, p, l, w, limits := fixture()
  route, why := policy.resolve(r, p, l, w, limits)
  testing.expect(t, why == .None)
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  control := policy.Control{ticket = {r.attempt, 42}}
  clock := Test_Clock{first = 100, next = 100 + limits.deadline_ms}
  if regression { clock.next = 99 }
  out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
  defer release(&out, context.allocator)
  testing.expect(t, clock.calls == 2 && g.state == .Spent)
  testing.expect(t, out.receipt.lifecycle.cause == .Timeout && out.receipt.lifecycle.phase == .Done)
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
  testing.expect(t, !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 }
}

// The first clock read occurs only after reservation. A callback attempting
// the same turn must see the held grant and cannot launch another driver.
Reentry_Clock :: struct {
 request: policy.Request,
 authority: policy.Policy,
 launcher: policy.Launcher,
 workspace: policy.Workspace,
 limits: policy.Limits,
 grant: ^policy.Grant,
 control: ^policy.Control,
 calls: int,
 admission: Admission,
 unchanged: bool,
 empty_receipt: bool,
}
reentry_clock_read :: proc(ctx: rawptr) -> u64 {
 c := (^Reentry_Clock)(ctx)
 c.calls += 1
 before_grant := c.grant^
 before_ticket := c.control.ticket
 before_started := c.control.started
 before_revoked := sync.atomic_load(&c.control.revoked)
 before_cancelled := sync.atomic_load(&c.control.cancelled)
 nested := execute(c.request, c.authority, c.launcher, c.workspace, c.limits, c.grant, c.control, {}, context.allocator)
 c.admission = nested.admission
 c.unchanged = c.grant.state == before_grant.state && c.grant.serial == before_grant.serial &&
     c.control.ticket == before_ticket && c.control.started == before_started &&
     sync.atomic_load(&c.control.revoked) == before_revoked &&
     sync.atomic_load(&c.control.cancelled) == before_cancelled
 c.empty_receipt = nested.receipt.ticket == (policy.Ticket{}) && nested.receipt.lifecycle.owner_grant == nil && nested.text == "" && !nested.receipt.output_valid && !nested.receipt.usage_valid
 release(&nested, context.allocator)
 policy.control_revoke(c.control)
 return 0
}

@(test)
worker_clock_reentry_cannot_reuse_reserved_grant :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 clock := Reentry_Clock{request = r, authority = p, launcher = l, workspace = w, limits = limits, grant = &g, control = &control}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, reentry_clock_read)
 defer release(&out, context.allocator)
 testing.expect_value(t, clock.admission, .Duplicate)
 testing.expect(t, clock.unchanged && clock.empty_receipt)
 testing.expect(t, clock.calls >= 1 && g.state == .Spent)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Revoked)
 testing.expect(t, !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
}

// Permission denial has priority over the exhausted progress budget and must
// never be forwarded, even after earlier progress filled that budget exactly.
@(test)
worker_permission_denial_precedes_exhausted_budget :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 limits.events = 1
 limits.stream_bytes = 1
 limits.result_bytes = 1
 p.ceilings = limits; l.ceilings = limits; w.ceilings = limits
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 state: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 recorder := Progress_Recorder{accept = true}
 run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &recorder, emit = record_progress}}
 testing.expect(t, emit(&run, agent.Event{kind = .TextDelta, text = "x"}))
 testing.expect(t, !emit(&run, agent.Event{kind = .PermissionDenied, text = "secret"}))
 testing.expect(t, state.cause == .Permission_Denied && state.events == 1 && state.bytes == 1 && recorder.calls == 1)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && state.unresolved && !state.published)
}

// An unknown event is a protocol failure even if the preceding event has
// exhausted both budgets. Its contents must not reach the progress sink.
@(test)
worker_invalid_event_precedes_exhausted_budget :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 limits.events = 1
 limits.stream_bytes = 1
 limits.result_bytes = 1
 p.ceilings = limits; l.ceilings = limits; w.ceilings = limits
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 state: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
 testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 recorder := Progress_Recorder{accept = true}
 run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &recorder, emit = record_progress}}
 testing.expect(t, emit(&run, agent.Event{kind = .TextDelta, text = "x"}))
 testing.expect(t, !emit(&run, agent.Event{kind = agent.Event_Kind(255), text = "secret"}))
 testing.expect(t, state.cause == .Protocol && state.events == 1 && state.bytes == 1 && recorder.calls == 1)
 // A later permission denial or ordinary progress cannot replace the first
 // stop cause or leak another event after the protocol failure.
 testing.expect(t, !emit(&run, agent.Event{kind = .PermissionDenied, text = "secret"}))
 testing.expect(t, !emit(&run, agent.Event{kind = .TextDelta, text = "later"}))
 testing.expect(t, state.cause == .Protocol && state.events == 1 && state.bytes == 1 && recorder.calls == 1)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && state.unresolved && !state.published)
}

// A transient allocation failure must remain visible even if Miko recovers
// and later allocations succeed; otherwise partial output could be published.
Probe_Test_Allocator :: struct { backing: mem.Allocator, fail_next: bool, fail_mode: mem.Allocator_Mode }
probe_test_allocate :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 state := (^Probe_Test_Allocator)(data)
 if mode == state.fail_mode && state.fail_next {
  state.fail_next = false
  return nil, .Out_Of_Memory
 }
 return state.backing.procedure(state.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(test)
worker_allocation_probe_remembers_recovered_failure :: proc(t: ^testing.T) {
 backing := Probe_Test_Allocator{backing = context.allocator, fail_next = true, fail_mode = .Alloc}
 probe := Allocation_Probe{backing = {probe_test_allocate, &backing}}
 bytes, err := probe_allocation(&probe, .Alloc, 16, 8, nil, 0)
 testing.expect(t, err == .Out_Of_Memory && len(bytes) == 0 && probe.failed)
 bytes, err = probe_allocation(&probe, .Alloc, 16, 8, nil, 0)
 testing.expect(t, err == .None && len(bytes) == 16 && probe.failed)
 if err == .None {
  _, free_err := probe_allocation(&probe, .Free, 0, 8, raw_data(bytes), len(bytes))
  testing.expect(t, free_err == .None && probe.failed)
 }
}

@(test)
worker_allocation_probe_remembers_failed_resize :: proc(t: ^testing.T) {
 backing := Probe_Test_Allocator{backing = context.allocator, fail_mode = .Resize}
 probe := Allocation_Probe{backing = {probe_test_allocate, &backing}}
 bytes, err := probe_allocation(&probe, .Alloc, 16, 8, nil, 0)
 testing.expect(t, err == .None && len(bytes) == 16 && !probe.failed)
 if err != .None { return }
 backing.fail_next = true
 _, err = probe_allocation(&probe, .Resize, 32, 8, raw_data(bytes), len(bytes))
 testing.expect(t, err == .Out_Of_Memory && probe.failed)
 _, err = probe_allocation(&probe, .Free, 0, 8, raw_data(bytes), len(bytes))
 testing.expect(t, err == .None && probe.failed)
}

// Expiry at the final pre-dispatch sample must not launch or charge the grant.
Final_Sample_Clock :: struct { calls: int, deadline: u64 }
final_sample_clock_read :: proc(ctx: rawptr) -> u64 {
 clock := (^Final_Sample_Clock)(ctx)
 clock.calls += 1
 return clock.deadline if clock.calls >= 3 else 0
}

@(test)
worker_expiry_at_final_pre_dispatch_sample :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 clock := Final_Sample_Clock{deadline = limits.deadline_ms}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, final_sample_clock_read)
 defer release(&out, context.allocator)
 testing.expect_value(t, clock.calls, 3)
 testing.expect(t, out.admission == .Ok && g.state == .Spent)
 testing.expect(t, out.receipt.lifecycle.phase == .Done && out.receipt.lifecycle.cause == .Timeout)
 testing.expect(t, !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.receipt.attempts == 0)
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil && out.receipt.lifecycle.owner_control == nil)
}

// Missing or unissued authority is Missing_Authority, never Duplicate: an
// unissued zero Grant{} has state Invalid, matching grant_reserve.
@(test)
worker_missing_or_unissued_authority :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 out := execute(r, p, l, w, limits, nil, &control, {}, context.allocator)
 defer release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Missing_Authority)
 testing.expect(t, g.state == .Fresh && !control.started && out.text == "")
 out = execute(r, p, l, w, limits, &g, nil, {}, context.allocator)
 testing.expect_value(t, out.admission, .Missing_Authority)
 testing.expect(t, g.state == .Fresh && out.text == "")
 zero: policy.Grant
 out = execute(r, p, l, w, limits, &zero, &control, {}, context.allocator)
 testing.expect_value(t, out.admission, .Missing_Authority)
 testing.expect(t, zero.state == .Invalid && g.state == .Fresh && !control.started && out.text == "")
}

// Reentry from the progress sink must see the held grant as Duplicate and
// leave the outer run running; the outer turn still settles exactly once.
Reentry_Sink :: struct {
 request: policy.Request,
 authority: policy.Policy,
 launcher: policy.Launcher,
 workspace: policy.Workspace,
 limits: policy.Limits,
 grant: ^policy.Grant,
 control: ^policy.Control,
 admission: Admission,
 grant_state: policy.Grant_State,
 calls: int,
}
reentry_emit :: proc(ctx: rawptr, record: Progress) -> bool {
 c := (^Reentry_Sink)(ctx)
 c.calls += 1
 nested := execute(c.request, c.authority, c.launcher, c.workspace, c.limits, c.grant, c.control, {}, context.allocator)
 c.admission = nested.admission
 c.grant_state = c.grant.state
 release(&nested, context.allocator)
 return true
}

@(test)
worker_progress_reentry_cannot_reuse_reserved_grant :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 sink_ctx := Reentry_Sink{request = r, authority = p, launcher = l, workspace = w, limits = limits, grant = &g, control = &control}
 ticket := policy.Ticket{r.attempt, 42}
 state: policy.Lifecycle
 testing.expect_value(t, policy.controlled_begin(&g, &state, &control, route, 42), .Ok)
 testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
 testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
 run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &sink_ctx, emit = reentry_emit}}
 testing.expect(t, emit(&run, agent.Event{kind = .TextDelta, text = "x"}))
 testing.expect_value(t, sink_ctx.admission, .Duplicate)
 testing.expect_value(t, sink_ctx.grant_state, .Held)
 testing.expect(t, sink_ctx.calls == 1 && state.phase == .Running && state.charged && !state.published)
 testing.expect(t, policy.grant_finish(&g, &state, ticket, policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, g.state == .Spent && state.published)
}

// A revocation landing inside the first clock read after reservation (the
// startup window, before dispatch) latches Revoked and never launches.
Revoking_Clock :: struct { control: ^policy.Control, calls: int, revoke_at: int }
revoking_clock_read :: proc(ctx: rawptr) -> u64 {
 c := (^Revoking_Clock)(ctx)
 c.calls += 1
 if c.calls >= c.revoke_at { policy.control_revoke(c.control) }
 return 0
}

@(test)
worker_startup_withdrawal_prevents_dispatch :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 clock := Revoking_Clock{control = &control, revoke_at = 1}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, revoking_clock_read)
 defer release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect(t, g.state == .Spent && !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Revoked)
 testing.expect(t, out.receipt.attempts == 0 && out.text == "")
}

// Post-return withdrawal: with the nonexistent-executable fixture the
// clock reads are 1 begin, 2 post-begin, 3 pre-dispatch, 4-6 driver polls,
// 7 post-return sample. Revoking inside read 7 (after the driver has
// returned) must latch at the final pre-commit sample, which then
// short-circuits before reading the clock again.
@(test)
worker_post_return_revocation_blocks_commit :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 clock := Revoking_Clock{control = &control, revoke_at = 7}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, revoking_clock_read)
 defer release(&out, context.allocator)
 testing.expect_value(t, out.admission, .Ok)
 testing.expect_value(t, clock.calls, 7)
 testing.expect(t, g.state == .Spent && out.receipt.lifecycle.charged && !out.receipt.lifecycle.published)
 testing.expect_value(t, out.receipt.lifecycle.cause, .Revoked)
 testing.expect_value(t, out.receipt.lifecycle.verdict, .Stopped)
 testing.expect(t, out.receipt.attempts == 0 && out.text == "" && !out.receipt.lifecycle.usage_committed)
}

// Synthetic sentinels in borrowed inputs never reach the receipt or output.
@(test)
worker_sentinel_not_disclosed_on_failure :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 sentinel := "SENTINEL-PROMPT-9f27-do-not-disclose"
 r.prompt = sentinel
 p.request = r
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, why, .None)
 g: policy.Grant
 testing.expect_value(t, policy.grant_issue(&g, route, 42), .Ok)
 control := policy.Control{ticket = {r.attempt, 42}}
 clock := Test_Clock{first = 100}
 out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
 defer release(&out, context.allocator)
 testing.expect(t, !strings.contains(out.text, sentinel) && out.text == "")
 testing.expect(t, out.receipt.lifecycle.ticket.serial == 42 && out.receipt.vendor == .Codex)
}

// T19. Admission accepts a tool level for Claude Code; this worker only builds a
// locked session, so it refuses before reserving authority or sampling a clock.
@(test)
worker_refuses_a_tool_level_it_cannot_express :: proc(t: ^testing.T) {
 for level in ([]agent.Access_Level{.ReadOnly, .WorkspaceWrite, .DangerFullAccess}) {
  r, p, l, w, limits := fixture()
  r.vendor, l.vendor, w.codex_home, p.codex_home = "claude-code", "claude-code", "", ""
  r.permission, r.access = .Node_Access, level
  p.request = r
  route, why := policy.resolve(r, p, l, w, limits)
  testing.expect_value(t, why, policy.Reason.None)
  g: policy.Grant
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  before_grant := g
  control := policy.Control{ticket = {r.attempt, 42}}
  before_control := control
  clock := Test_Clock{first = 100}
  out := execute_with_clock(r, p, l, w, limits, &g, &control, {}, context.allocator, &clock, test_clock_read)
  defer release(&out, context.allocator)
  testing.expect_value(t, out.admission, Admission.Rejected)
  testing.expect_value(t, out.reason, policy.Reason.Unsupported_Feature)
  testing.expect(t, g == before_grant && control == before_control && clock.calls == 0)
  testing.expect(t, out.receipt.attempts == 0 && !out.receipt.lifecycle.charged && out.text == "")
 }
}
