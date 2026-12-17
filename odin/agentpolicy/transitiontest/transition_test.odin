package transitiontest

import "core:testing"
import policy ".."

@(test)
public_grant_transitions_bind_and_settle :: proc(t: ^testing.T) {
 caps := policy.Limits{300000, 1048576, 65536, 4096}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := policy.resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, policy.Reason.None)
 g: policy.Grant
 run: policy.Lifecycle
 testing.expect_value(t, policy.grant_issue(&g, route, 42), policy.Grant_Result.Ok)
 testing.expect_value(t, policy.grant_begin(&g, &run, route, 43), policy.Grant_Result.Stale)
 testing.expect(t, g.state == .Fresh && run.phase == .Idle)
 testing.expect_value(t, policy.grant_begin(&g, &run, route, 42), policy.Grant_Result.Ok)
 ticket := policy.Ticket{r.attempt, 42}
 // Two independently valid grants can share ticket fields. A lifecycle must
 // remain attached to its own grant even when the other route is admissible.
 alternate_policy := p
 alternate_policy.revision += 1
 alternate, alternate_reason := policy.resolve(r, alternate_policy, l, w, caps)
 testing.expect_value(t, alternate_reason, policy.Reason.None)
 other: policy.Grant
 other_run: policy.Lifecycle
 testing.expect_value(t, policy.grant_issue(&other, alternate, 42), policy.Grant_Result.Ok)
 testing.expect_value(t, policy.grant_begin(&other, &other_run, alternate, 42), policy.Grant_Result.Ok)
 control := policy.Control{ticket = ticket}
 before_control, before_owner_run, before_other := control, run, other
 testing.expect(t, !policy.control_begin(&control, &run, &other, ticket, 0))
 testing.expect(t, control == before_control && run == before_owner_run && other == before_other)
 // Even a byte-identical copy is not the grant that owns this lifecycle.
 copied := g
 before_copy, original_grant := copied, g
 testing.expect(t, !policy.control_begin(&control, &run, &copied, ticket, 0))
 testing.expect(t, control == before_control && run == before_owner_run && copied == before_copy && g == original_grant)
 testing.expect(t, policy.lifecycle_dispatch(&run, ticket))
 before_owner_run = run
 testing.expect(t, !policy.grant_finish(&copied, &run, ticket, policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, run == before_owner_run && copied == before_copy && g == original_grant)
 before_owner_run, before_other = run, other
 testing.expect(t, !policy.grant_finish(&other, &run, ticket, policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
 testing.expect(t, run == before_owner_run && other == before_other)
 // Each ticket component fences settlement and publication.
 for field in 0..<7 {
  forged := ticket
  switch field {
  case 0: forged.attempt.run += 1
  case 1: forged.attempt.generation += 1
  case 2: forged.attempt.owner += 1
  case 3: forged.attempt.execution += 1
  case 4: forged.attempt.step += 1
  case 5: forged.attempt.node += 1
  case 6: forged.serial += 1
  }
  before_g, before_run := g, run
  testing.expect(t, !policy.grant_finish(&g, &run, forged, policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
  testing.expect(t, g == before_g && run == before_run)
 }
 before_return_g, before_return_run := g, run
 testing.expect(t, !policy.grant_finish(&g, &run, ticket, policy.Finish_Facts{}))
 testing.expect(t, g == before_return_g && run == before_return_run)
 wrong := ticket; wrong.attempt.owner += 1
 before_g, before_run := g, run
 testing.expect(t, !policy.grant_finish(&g, &run, wrong, policy.Finish_Facts{returned = true}))
 testing.expect(t, g == before_g && run == before_run)
 // Invalid stop evidence must not spend authority or publish even when all
 // other evidence would permit success. A valid retry must still succeed.
 invalid := policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true, final_stop = policy.Stop_Cause(255)}
 testing.expect(t, !policy.grant_finish(&g, &run, ticket, invalid))
 testing.expect(t, g == before_g && run == before_run)
 facts := policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}
 testing.expect(t, policy.grant_finish(&g, &run, ticket, facts))
 testing.expect(t, g.state == .Spent && run.phase == .Done && run.published)
 settled_g, settled_run := g, run
 testing.expect(t, !policy.grant_finish(&g, &run, ticket, facts))
 testing.expect(t, g == settled_g && run == settled_run)
}

@(test)
public_grant_rejects_valid_binding_substitutions :: proc(t: ^testing.T) {
 caps := policy.Limits{300000, 1048576, 65536, 4096}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := policy.resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, policy.Reason.None)
 for change in 0..<21 {
  rr, pp, ll, ww, limits := r, p, l, w, caps
  switch change {
  case 0: rr.attempt.run += 1; pp.request = rr
  case 1: rr.attempt.generation += 1; pp.request = rr
  case 2: rr.attempt.owner += 1; pp.request = rr
  case 3: rr.attempt.execution += 1; pp.request = rr
  case 4: rr.attempt.step += 1; pp.request = rr
  case 5: rr.attempt.node += 1; pp.request = rr
  case 6: rr.prompt = "other"; pp.request = rr
  case 7: rr.model = "model-2"; pp.request = rr; ll.model = rr.model
  case 8: pp.revision += 1
  case 9: ll.id += 1; pp.launcher_id = ll.id; ww.launcher_id = ll.id
  case 10: ll.revision += 1; pp.launcher_revision = ll.revision
  case 11: ww.id += 1; rr.workspace_id = ww.id; pp.request = rr
  case 12: ww.revision += 1; pp.workspace_revision = ww.revision
  case 13: ll.executable = "/bin/other"; pp.executable = ll.executable
  case 14: ww.home = "/work/other"; pp.home = ww.home
  case 15: ww.codex_home = "/work/other"; pp.codex_home = ww.codex_home
  case 16: limits.events -= 1
  case 17: limits.deadline_ms -= 1
  case 18: limits.stream_bytes -= 1
  case 19: limits.result_bytes -= 1
  case 20: ww.cwd = "/other"; ww.home = "/other/home"; ww.codex_home = "/other/codex"; pp.cwd = ww.cwd; pp.home = ww.home; pp.codex_home = ww.codex_home
  }
  alternate, why := policy.resolve(rr, pp, ll, ww, limits)
  testing.expect_value(t, why, policy.Reason.None)
  g: policy.Grant
  run: policy.Lifecycle
  testing.expect_value(t, policy.grant_issue(&g, route, 42), policy.Grant_Result.Ok)
  before_g, before_run := g, run
  testing.expect_value(t, policy.grant_begin(&g, &run, alternate, 42), policy.Grant_Result.Stale)
  testing.expect(t, g == before_g && run == before_run)
  control := policy.Control{ticket = policy.Ticket{r.attempt, 42}}
  before_control := control
  testing.expect_value(t, policy.controlled_begin(&g, &run, &control, alternate, 42), policy.Grant_Result.Stale)
  testing.expect(t, g == before_g && run == before_run && control == before_control)
  testing.expect_value(t, policy.controlled_begin(&g, &run, &control, route, 42), policy.Grant_Result.Ok)
 }
}

@(test)
public_revocation_before_dispatch_never_publishes :: proc(t: ^testing.T) {
 caps := policy.Limits{300000, 1048576, 65536, 4096}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := policy.resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, policy.Reason.None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 run: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect_value(t, policy.grant_issue(&g, route, 42), policy.Grant_Result.Ok)
 testing.expect_value(t, policy.controlled_begin(&g, &run, &control, route, 42), policy.Grant_Result.Ok)
 testing.expect(t, policy.control_begin(&control, &run, &g, ticket, 100))
 policy.control_cancel(&control)
 policy.control_revoke(&control)
 _, cause, accepted := policy.control_sample(&control, &run, ticket, 110)
 testing.expect(t, accepted && cause == .Revoked && run.phase == .Stopping)
 before := run
 testing.expect(t, !policy.lifecycle_dispatch(&run, ticket) && run == before)
 facts := policy.Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true, usage_present = true}
 testing.expect(t, policy.grant_finish(&g, &run, ticket, facts))
 testing.expect(t, g.state == .Spent && run.phase == .Done && !run.charged && !run.published && !run.usage_committed && run.verdict == .Stopped)
 settled_g, settled_run := g, run
 testing.expect(t, !policy.grant_finish(&g, &run, ticket, facts))
 testing.expect(t, g == settled_g && run == settled_run)
}

@(test)
public_control_uses_held_grant_deadline :: proc(t: ^testing.T) {
 caps := policy.Limits{300000, 1048576, 65536, 4096}
 limits := policy.Limits{3, 1024, 512, 10}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := policy.resolve(r, p, l, w, limits)
 testing.expect_value(t, reason, policy.Reason.None)
 ticket := policy.Ticket{r.attempt, 42}
 g: policy.Grant
 run: policy.Lifecycle
 control := policy.Control{ticket = ticket}
 testing.expect_value(t, policy.grant_issue(&g, route, 42), policy.Grant_Result.Ok)
 testing.expect_value(t, policy.controlled_begin(&g, &run, &control, route, 42), policy.Grant_Result.Ok)
 wrong := g
 wrong.serial += 1
 before_control, before_run, before_g := control, run, g
 testing.expect(t, !policy.control_begin(&control, &run, &wrong, ticket, 100))
 testing.expect(t, control == before_control && run == before_run && g == before_g)
 testing.expect(t, policy.control_begin(&control, &run, &g, ticket, 100))
 remaining, cause, ok := policy.control_sample(&control, &run, ticket, 102)
 testing.expect(t, ok && remaining == 1 && cause == .None && run.phase == .Held)
 remaining, cause, ok = policy.control_sample(&control, &run, ticket, 103)
 testing.expect(t, ok && remaining == 0 && cause == .Timeout && run.phase == .Stopping)
 testing.expect(t, policy.grant_finish(&g, &run, ticket, policy.Finish_Facts{}))
 testing.expect(t, g.state == .Spent && !run.charged && !run.published)
}
