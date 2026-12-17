#+build darwin
package worker

import "core:testing"
import "core:time"
import agent "../../../vendor/miko/agent"
import policy ".."

fixture :: proc() -> (r: policy.Request, p: policy.Policy, l: policy.Launcher, w: policy.Workspace, limits: policy.Limits) {
 limits = {10000, 4096, 1024, 10}
 r = {attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l = {id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/nonexistent-agentpolicy-fixture", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 w = {id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 p = {consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = limits}
 return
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
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil)
 testing.expect(t, !out.receipt.lifecycle.charged && !out.receipt.lifecycle.published && out.text == "")
 again := execute(r, p, l, w, limits, &g, &control, {}, context.allocator)
 testing.expect(t, again.admission == .Duplicate)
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
 testing.expect(t, out.receipt.lifecycle.owner_grant == nil)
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

@(test)
worker_progress_stops_and_does_not_forward_denial :: proc(t: ^testing.T) {
 r, p, l, w, limits := fixture()
 route, why := policy.resolve(r, p, l, w, limits)
 testing.expect(t, why == .None)
 ticket := policy.Ticket{r.attempt, 42}
 for scenario in 0..<3 {
  g: policy.Grant
  state: policy.Lifecycle
  control := policy.Control{ticket = ticket}
  testing.expect(t, policy.grant_issue(&g, route, 42) == .Ok)
  testing.expect(t, policy.controlled_begin(&g, &state, &control, route, 42) == .Ok)
  testing.expect(t, policy.control_begin(&control, &state, &g, ticket, 0))
  testing.expect(t, policy.lifecycle_dispatch(&state, ticket))
  recorder := Progress_Recorder{accept = scenario != 1}
  run := Run{control = &control, lifecycle = &state, ticket = ticket, origin = time.tick_now(), sink = {ctx = &recorder, emit = record_progress}}
  if scenario == 2 {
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
  testing.expect(t, out.receipt.lifecycle.owner_grant == nil)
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
 before_control := c.control^
 nested := execute(c.request, c.authority, c.launcher, c.workspace, c.limits, c.grant, c.control, {}, context.allocator)
 c.admission = nested.admission
 c.unchanged = c.grant.state == before_grant.state && c.grant.serial == before_grant.serial && c.control.ticket == before_control.ticket && c.control.started == before_control.started && c.control.revoked == before_control.revoked && c.control.cancelled == before_control.cancelled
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
