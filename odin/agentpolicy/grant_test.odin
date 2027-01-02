#+test
package agentpolicy

import "core:testing"

@(test)
grant_reservation_is_bound_and_one_use :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 g: Grant
 forged := route; forged.vendor = .ClaudeCode
 testing.expect_value(t, grant_issue(&g, forged, 1), Grant_Result.Invalid)
 testing.expect_value(t, grant_issue(&g, route, 1), Grant_Result.Ok)
 testing.expect_value(t, grant_issue(&g, route, 2), Grant_Result.Duplicate)
 testing.expect_value(t, grant_reserve(&g, route, 2), Grant_Result.Stale)
 testing.expect_value(t, grant_reserve(&g, forged, 1), Grant_Result.Stale)
 testing.expect_value(t, g.state, Grant_State.Fresh)
 testing.expect_value(t, grant_reserve(&g, route, 1), Grant_Result.Ok)
 testing.expect_value(t, grant_reserve(&g, route, 1), Grant_Result.Duplicate)
 testing.expect_value(t, grant_spend(&g, 2), Grant_Result.Stale)
 testing.expect_value(t, g.state, Grant_State.Held)
 testing.expect_value(t, grant_spend(&g, 1), Grant_Result.Ok)
 testing.expect_value(t, grant_spend(&g, 1), Grant_Result.Duplicate)
 testing.expect_value(t, grant_reserve(&g, route, 1), Grant_Result.Duplicate)
}

@(test)
grant_rejects_another_valid_binding_without_consuming_owner :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 other_request := r
 other_request.prompt = "another prompt"
 other_policy := p
 other_policy.request = other_request
 other, other_reason := resolve(other_request, other_policy, l, w, caps)
 testing.expect_value(t, other_reason, Reason.None)
 g: Grant
 testing.expect_value(t, grant_issue(&g, route, 0), Grant_Result.Invalid)
 testing.expect_value(t, g.state, Grant_State.Invalid)
 testing.expect_value(t, grant_issue(&g, route, 42), Grant_Result.Ok)
 testing.expect_value(t, grant_reserve(&g, other, 42), Grant_Result.Stale)
 testing.expect_value(t, g.state, Grant_State.Fresh)
 testing.expect_value(t, grant_reserve(&g, route, 42), Grant_Result.Ok)
 testing.expect_value(t, grant_spend(&g, 0), Grant_Result.Stale)
 testing.expect_value(t, g.state, Grant_State.Held)
 testing.expect_value(t, grant_spend(&g, 42), Grant_Result.Ok)
}

@(test)
grant_and_lifecycle_settle_together :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 g: Grant
 s: Lifecycle
 testing.expect_value(t, grant_issue(&g, route, 42), Grant_Result.Ok)
 testing.expect_value(t, grant_begin(&g, &s, route, 43), Grant_Result.Stale)
 testing.expect(t, g.state == .Fresh && s.phase == .Idle)
 testing.expect_value(t, grant_begin(&g, &s, route, 42), Grant_Result.Ok)
 ticket := Ticket{r.attempt, 42}
 control := Control{ticket = ticket}
 testing.expect(t, control_begin(&control, &s, &g, ticket, 0))
 testing.expect(t, lifecycle_dispatch(&s, ticket))
 before_g, before_s := g, s
 testing.expect(t, !grant_finish(&g, &s, ticket, Finish_Facts{}))
 testing.expect(t, g == before_g && s == before_s)
 other := ticket; other.attempt.owner += 1
 testing.expect(t, !grant_finish(&g, &s, other, Finish_Facts{returned = true}))
 testing.expect(t, g == before_g && s == before_s)
 // Every component of the ticket fences settlement, including serial.
 for field in 0..<7 {
  stale := ticket
  switch field {
  case 0: stale.attempt.run += 1
  case 1: stale.attempt.generation += 1
  case 2: stale.attempt.owner += 1
  case 3: stale.attempt.execution += 1
  case 4: stale.attempt.step += 1
  case 5: stale.attempt.node += 1
  case 6: stale.serial += 1
  }
  testing.expect(t, !grant_finish(&g, &s, stale, Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}))
  testing.expect(t, g == before_g && s == before_s)
 }
 invalid_stop := Finish_Facts{returned = true, final_stop = Stop_Cause(255)}
 testing.expect(t, !grant_finish(&g, &s, ticket, invalid_stop))
 testing.expect(t, g == before_g && s == before_s)
 facts := Finish_Facts{returned = true, attempts = 1, stop_class = .End_Turn, output_valid = true, usage_valid = true}
 testing.expect(t, grant_finish(&g, &s, ticket, facts))
 testing.expect(t, g.state == .Spent && s.phase == .Done && s.published)
 testing.expect(t, s.owner_grant == nil && s.owner_control == nil)
 before_g, before_s = g, s
 testing.expect(t, !grant_finish(&g, &s, ticket, facts) && g == before_g && s == before_s)
}

@(test)
grant_prelaunch_stop_spends_without_dispatch :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 g: Grant
 s: Lifecycle
 testing.expect_value(t, grant_issue(&g, route, 42), Grant_Result.Ok)
 ticket := Ticket{r.attempt, 42}
 control := Control{ticket = ticket}
 testing.expect_value(t, controlled_begin(&g, &s, &control, route, 42), Grant_Result.Ok)
 // Cancellation may be observed before the clock or driver is started.
 control_cancel(&control)
 cause, accepted := control_sample_flags(&control, &s, ticket)
 testing.expect(t, accepted && cause == .Cancelled && !control.started)
 testing.expect(t, s.owner_grant == &g && s.owner_control == &control)
 stale := ticket; stale.serial += 1
 before_grant, before_run := g, s
 testing.expect(t, !grant_finish(&g, &s, stale, Finish_Facts{}))
 testing.expect(t, g == before_grant && s == before_run)
 testing.expect(t, !lifecycle_dispatch(&s, ticket))
 testing.expect(t, grant_finish(&g, &s, ticket, Finish_Facts{}))
 testing.expect(t, s.owner_grant == nil && s.owner_control == nil)
 testing.expect(t, g.state == .Spent && s.phase == .Done && s.cause == .Cancelled && s.verdict == .Stopped)
 testing.expect(t, !s.charged && !s.published && !s.usage_committed && !s.unresolved)
 before_g, before_s := g, s
 testing.expect(t, !grant_finish(&g, &s, ticket, Finish_Facts{}) && g == before_g && s == before_s)
}

// A competing lifecycle must not consume the owner's fresh grant.
@(test)
grant_begin_rejects_busy_lifecycle_without_mutation :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 g: Grant
 testing.expect_value(t, grant_issue(&g, route, 42), Grant_Result.Ok)
 s: Lifecycle
 testing.expect(t, lifecycle_begin(&s, Ticket{r.attempt, 99}, 1, 1))
 before_g, before_s := g, s
 testing.expect_value(t, grant_begin(&g, &s, route, 42), Grant_Result.Duplicate)
 testing.expect(t, g == before_g && s == before_s)
 fresh: Lifecycle
 testing.expect_value(t, grant_begin(&g, &fresh, route, 42), Grant_Result.Ok)
 testing.expect(t, g.state == .Held && fresh.phase == .Held)
}

// A route whose consent has been withdrawn cannot reserve the issued grant.
@(test)
grant_rechecks_consent_before_reservation :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := resolve(r, p, l, w, caps)
 testing.expect_value(t, reason, Reason.None)
 g: Grant
 s: Lifecycle
 testing.expect_value(t, grant_issue(&g, route, 42), Grant_Result.Ok)
 withdrawn := route
 withdrawn.policy.consent = false
 before_g, before_s := g, s
 testing.expect_value(t, grant_begin(&g, &s, withdrawn, 42), Grant_Result.Stale)
 testing.expect(t, g == before_g && s == before_s)
 testing.expect_value(t, grant_begin(&g, &s, route, 42), Grant_Result.Ok)
}

// Missing state pointers must not mutate the state that is present.
@(test)
grant_transitions_reject_missing_state_without_mutation :: proc(t: ^testing.T) {
 g := Grant{state = .Fresh, serial = 42}
 s := Lifecycle{}
 before_g, before_s := g, s
 route: Route
 ticket: Ticket
 testing.expect_value(t, grant_issue(nil, route, 42), Grant_Result.Invalid)
 testing.expect_value(t, grant_reserve(nil, route, 42), Grant_Result.Invalid)
 testing.expect_value(t, grant_spend(nil, 42), Grant_Result.Invalid)
 testing.expect_value(t, grant_begin(nil, &s, route, 42), Grant_Result.Invalid)
 testing.expect_value(t, grant_begin(&g, nil, route, 42), Grant_Result.Invalid)
 testing.expect(t, !grant_finish(nil, &s, ticket, Finish_Facts{}))
 testing.expect(t, !grant_finish(&g, nil, ticket, Finish_Facts{}))
 testing.expect(t, g == before_g && s == before_s)
}

@(test)
controlled_reservation_fences_control_identity :: proc(t: ^testing.T) {
 caps := Limits{300000, 1048576, 65536, 4096}
 r := Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, why := resolve(r, p, l, w, caps)
 testing.expect_value(t, why, Reason.None)
 g: Grant
 s: Lifecycle
 ticket := Ticket{r.attempt, 42}
 c := Control{ticket = ticket}
 testing.expect_value(t, grant_issue(&g, route, 42), Grant_Result.Ok)
 bad := c; bad.ticket.attempt.owner += 1
 before_g, before_s, before_c := g, s, bad
 testing.expect_value(t, controlled_begin(&g, &s, &bad, route, 42), Grant_Result.Stale)
 testing.expect(t, g == before_g && s == before_s && bad == before_c)
 // An otherwise matching ticket does not authorize a substituted route.
 // Each refusal must leave the original grant usable by its real owner.
 for field in 0..<5 {
  changed := route
  switch field {
  case 0: changed.request.prompt = "other"
  case 1: changed.policy.revision += 1
  case 2: changed.launcher.revision += 1
  case 3: changed.workspace.revision += 1
  case 4: changed.limits.deadline_ms -= 1
  }
  before_g, before_s, before_c = g, s, c
  testing.expect_value(t, controlled_begin(&g, &s, &c, changed, 42), Grant_Result.Stale)
  testing.expect(t, g == before_g && s == before_s && c == before_c)
 }
 testing.expect_value(t, controlled_begin(&g, &s, &c, route, 42), Grant_Result.Ok)
 testing.expect(t, g.state == .Held && s.phase == .Held && s.ticket == ticket)
 testing.expect(t, control_begin(&c, &s, &g, ticket, 100))
 testing.expect_value(t, controlled_begin(&g, &s, &c, route, 42), Grant_Result.Duplicate)
}
