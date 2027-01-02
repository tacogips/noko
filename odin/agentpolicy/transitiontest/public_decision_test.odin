#+test
package transitiontest

import "core:fmt"
import "core:testing"
import p ".."

@(private)
Public_Decision_Row :: struct {
 engine: p.Decision_Provider,
 operation: p.Decision_Operation,
 base, target: string,
}

@(private, rodata)
PUBLIC_DECISION_ROWS := [3]Public_Decision_Row{
 {.OpenRouter, .Decisions, "https://openrouter.ai/api", "https://openrouter.ai/api/alpha/decisions"},
 {.OpenRouter, .Extractions, "https://openrouter.ai/api", "https://openrouter.ai/api/alpha/extractions"},
 {.TypeSafe, .Decisions, "https://api.typesafe.ai/v1", "https://api.typesafe.ai/v1/systemone"},
}

@(private)
public_decision_fixture :: proc(row: Public_Decision_Row, model: string, control: ^p.Control, source: ^p.Decision_Source, authority: p.Public_Decision_Authority) -> p.Decision_Route {
 ticket := p.Ticket{p.Attempt{1, 9, 2, 3, 4, 5}, 6}
 control.ticket = ticket
 binding := p.Decision_Binding{
  destination = {row.engine, row.operation, .Public, .Other, "fixture", model, row.base, row.target, 1},
  ticket = ticket, workspace_id = 7, start_ms = 100, expiry_ms = 110,
  control = control, source = source, public_authority = authority,
 }
 binding.digest[0] = 1
 limits := p.Limits{10, 1024, 512, 1}
 permit := p.Decision_Permission{binding = binding, operations = {.Decision}, exact_size = 9, ceilings = limits}
 return {
  request = {binding, 9}, limits = limits,
  policy = {permit = permit, consent = true, revision = 3, launcher_id = 4, launcher_revision = 5, workspace_revision = 6},
  launcher = {permit = permit, id = 4, revision = 5, restricted = true},
  workspace = {permit = permit, id = 7, revision = 6, launcher_id = 4, isolated = true},
 }
}

@(private)
public_decision_bind_all :: proc(route: ^p.Decision_Route, binding: p.Decision_Binding) {
 route.request.binding = binding
 route.policy.permit.binding = binding
 route.launcher.permit.binding = binding
 route.workspace.permit.binding = binding
}

@(test)
test_public_decision_issue_and_settle :: proc(t: ^testing.T) {
 model_buf: [16]u8
 model := fmt.bprintf(model_buf[:], "%d", len(PUBLIC_DECISION_ROWS))
 for row in PUBLIC_DECISION_ROWS {
  control: p.Control
  source: p.Decision_Source
  reader: u64
  authority := p.Public_Decision_Authority{consent = true, credential_source_id = 11, generation = 9, reader_identity = &reader}
  route := public_decision_fixture(row, model, &control, &source, authority)
  checked, reason := p.resolve_public_decision(route.request, route.policy, route.launcher, route.workspace, route.limits, authority)
  testing.expect_value(t, reason, p.Decision_Reason.None)
  testing.expect(t, checked == route)
  _, local_reason := p.resolve_decision(route.request, route.policy, route.launcher, route.workspace, route.limits)
  testing.expect_value(t, local_reason, p.Decision_Reason.Unsupported)

  grant: p.Decision_Grant
  run: p.Decision_Run
  testing.expect_value(t, p.decision_issue(&grant, route), p.Grant_Result.Invalid)
  testing.expect(t, grant == (p.Decision_Grant{}))
  if !testing.expect_value(t, p.decision_issue_public(&grant, checked, authority), p.Grant_Result.Ok) { continue }
  saved := grant
  testing.expect_value(t, p.decision_issue_public(&grant, checked, authority), p.Grant_Result.Duplicate)
  copied := grant
  testing.expect_value(t, p.decision_begin(&copied, &run, route), p.Grant_Result.Invalid)
  testing.expect(t, grant == saved && run == (p.Decision_Run{}))
  testing.expect_value(t, p.decision_begin(&grant, &run, route), p.Grant_Result.Ok)
  ticket := route.request.binding.ticket
  testing.expect(t, p.decision_dispatch(&run, &grant, ticket, 101, .None))
  testing.expect(t, !p.decision_dispatch(&run, &grant, ticket, 101, .None))
  changed := route
  changed.policy.revision += 1
  testing.expect(t, !p.decision_send(&run, &grant, changed, 102, .None))
  testing.expect(t, p.decision_send(&run, &grant, route, 102, .None))
  testing.expect(t, !p.decision_send(&run, &grant, route, 102, .None))
  testing.expect(t, !p.decision_finish(&run, &grant, ticket, {}, 103, .None))
  facts := p.Decision_Facts{returned = true, complete = true, clean = true, answer_valid = true, usage_valid = true,
                           status = 200, sends = 1, possible_write = true, usage = {present = true, input_tokens = 8}}
  testing.expect(t, p.decision_finish(&run, &grant, ticket, facts, 104, .None))
  testing.expect_value(t, run.receipt.verdict, p.Verdict.Ok)
  testing.expect_value(t, run.receipt.engine, row.engine)
  testing.expect_value(t, run.receipt.operation, row.operation)
  testing.expect(t, run.receipt.ticket == ticket && run.receipt.digest == route.request.binding.digest)
  testing.expect(t, run.receipt.usage == facts.usage && !run.receipt.unresolved)
  testing.expect(t, grant == (p.Decision_Grant{state = .Spent}))
  testing.expect(t, !p.decision_finish(&run, &grant, ticket, facts, 105, .None))
 }
}

@(test)
test_public_decision_rejects_non_table_destinations :: proc(t: ^testing.T) {
 model_buf: [16]u8
 model := fmt.bprintf(model_buf[:], "%d", 1)
 control: p.Control
 source: p.Decision_Source
 reader: u64
 authority := p.Public_Decision_Authority{true, 11, 9, &reader}
 for row in ([?]Public_Decision_Row{
  {.TypeSafe, .Extractions, "https://api.typesafe.ai/v1", "https://api.typesafe.ai/v1/alpha/extractions"},
  {.OpenRouter, .Decisions, "https://api.typesafe.ai/api", "https://api.typesafe.ai/api/alpha/decisions"},
  {.OpenRouter, .Decisions, "http://openrouter.ai/api", "http://openrouter.ai/api/alpha/decisions"},
  {.OpenRouter, .Decisions, "https://OpenRouter.ai/api", "https://OpenRouter.ai/api/alpha/decisions"},
  {.OpenRouter, .Decisions, "https://openrouter.ai.evil/api", "https://openrouter.ai.evil/api/alpha/decisions"},
  {.OpenRouter, .Decisions, "https://user@openrouter.ai/api", "https://user@openrouter.ai/api/alpha/decisions"},
  {.OpenRouter, .Decisions, "https://openrouter.ai:443/api", "https://openrouter.ai:443/api/alpha/decisions"},
  {.OpenRouter, .Decisions, "https://openrouter.ai/api/", "https://openrouter.ai/api//alpha/decisions"},
  {.OpenRouter, .Decisions, "https://openrouter.ai/api", "https://openrouter.ai/api/v1/chat/completions"},
  {.OpenRouter, .Decisions, "https://openrouter.ai/api", "https://openrouter.ai/api/alpha/extractions"},
  {.OpenRouter, .Decisions, "https://openrouter.ai/api", "https://openrouter.ai/api/alpha/%64ecisions"},
  {.OpenRouter, .Decisions, "https://openrouter.ai/api", "https://openrouter.ai/api/alpha/decisions?x"},
  {.OpenRouter, .Decisions, "https://openrouter.ai/api", "https://openrouter.ai/api/alpha/decisions#x"},
 }) {
  route := public_decision_fixture(row, model, &control, &source, authority)
  checked, reason := p.resolve_public_decision(route.request, route.policy, route.launcher, route.workspace, route.limits, authority)
  testing.expectf(t, reason != .None && checked == (p.Decision_Route{}), "admitted %s", row.target)
  grant: p.Decision_Grant
  testing.expect_value(t, p.decision_issue_public(&grant, route, authority), p.Grant_Result.Invalid)
  testing.expect(t, grant == (p.Decision_Grant{}))
 }
}

@(test)
test_public_decision_rejects_authority_substitution :: proc(t: ^testing.T) {
 model_buf: [16]u8
 model := fmt.bprintf(model_buf[:], "%d", 2)
 control, foreign_control: p.Control
 source, foreign_source: p.Decision_Source
 reader, foreign_reader: u64
 authority := p.Public_Decision_Authority{true, 11, 9, &reader}
 original := public_decision_fixture(PUBLIC_DECISION_ROWS[0], model, &control, &source, authority)
 foreign_control.ticket = control.ticket
 grant: p.Decision_Grant
 if !testing.expect_value(t, p.decision_issue_public(&grant, original, authority), p.Grant_Result.Ok) { return }
 saved := grant
 for field in 0 ..< 14 {
  route := original
  supplied := authority
  switch field {
  case 0: supplied = {}
  case 1: supplied.consent = false
  case 2: supplied.credential_source_id = 0
  case 3: supplied.generation += 1
  case 4: supplied.reader_identity = nil
  case 5: supplied.reader_identity = &foreign_reader
  case 6: route.request.binding.public_authority.reader_identity = &foreign_reader
  case 7: route.policy.permit.binding.public_authority.reader_identity = &foreign_reader
  case 8: route.launcher.permit.binding.public_authority.credential_source_id += 1
  case 9: route.workspace.permit.binding.public_authority.generation += 1
  case 10: route.workspace.permit.operations += {.Turn}
  case 11: route.workspace.allow_read = true
  case 12: route.launcher.allow_launch = true
  case 13: route.policy.consent = false
  }
  checked, reason := p.resolve_public_decision(route.request, route.policy, route.launcher, route.workspace, route.limits, supplied)
  testing.expectf(t, reason == .Denied && checked == (p.Decision_Route{}), "authority case %d", field)
  rejected: p.Decision_Grant
  testing.expect_value(t, p.decision_issue_public(&rejected, route, supplied), p.Grant_Result.Invalid)
  testing.expect(t, rejected == (p.Decision_Grant{}))
 }
 for field in 0 ..< 10 {
  route := original
  binding := route.request.binding
  switch field {
  case 0: binding.public_authority.reader_identity = &foreign_reader
  case 1: binding.public_authority.credential_source_id += 1
  case 2: binding.source = &foreign_source
  case 3: binding.control = &foreign_control
  case 4: binding.digest[0] += 1
  case 5: binding.destination.revision += 1
  case 6: route.policy.revision += 1
  case 7: route.limits.result_bytes -= 1
  case 8:
   binding.start_ms += 1
   binding.expiry_ms += 1
  case 9:
   route.request.size += 1
   route.policy.permit.exact_size += 1
   route.launcher.permit.exact_size += 1
   route.workspace.permit.exact_size += 1
  }
  public_decision_bind_all(&route, binding)
  _, reason := p.resolve_public_decision(route.request, route.policy, route.launcher, route.workspace, route.limits, binding.public_authority)
  testing.expectf(t, reason == .None, "coherent substitution case %d", field)
  run: p.Decision_Run
  testing.expect_value(t, p.decision_begin(&grant, &run, route), p.Grant_Result.Stale)
  testing.expect(t, grant == saved && run == (p.Decision_Run{}))
 }

 // A valid local candidate cannot choose the resolver for the public issuer.
 local := original
 binding := local.request.binding
 binding.destination.mode = .Loopback
 binding.destination.base = "http://127.0.0.1:1234/api"
 binding.destination.target = "http://127.0.0.1:1234/api/alpha/decisions"
 binding.public_authority = {}
 public_decision_bind_all(&local, binding)
 local_grant: p.Decision_Grant
 run: p.Decision_Run
 testing.expect_value(t, p.decision_issue_public(&local_grant, local, authority), p.Grant_Result.Invalid)
 testing.expect_value(t, p.decision_issue(&local_grant, local), p.Grant_Result.Ok)
 testing.expect_value(t, p.decision_begin(&grant, &run, local), p.Grant_Result.Stale)
 testing.expect_value(t, p.decision_begin(&local_grant, &run, original), p.Grant_Result.Stale)
 testing.expect(t, grant == saved && local_grant.state == .Fresh && run == (p.Decision_Run{}))

 local.workspace.permit.binding.public_authority = authority
 _, local_reason := p.resolve_decision(local.request, local.policy, local.launcher, local.workspace, local.limits)
 testing.expect_value(t, local_reason, p.Decision_Reason.Denied)

 // Clearing the public seal and relabeling the public URL still cannot
 // produce a local grant.
 binding.destination.base = original.request.binding.destination.base
 binding.destination.target = original.request.binding.destination.target
 public_decision_bind_all(&local, binding)
 rejected: p.Decision_Grant
 testing.expect_value(t, p.decision_issue(&rejected, local), p.Grant_Result.Invalid)
 testing.expect(t, rejected == (p.Decision_Grant{}))
}

@(test)
test_public_decision_deadline_and_revoked_settlement :: proc(t: ^testing.T) {
 model_buf: [16]u8
 model := fmt.bprintf(model_buf[:], "%d", 3)
 control: p.Control
 source: p.Decision_Source
 reader: u64
 authority := p.Public_Decision_Authority{true, 11, 9, &reader}
 for deadline in ([?]u64{60000, 60001}) {
  route := public_decision_fixture(PUBLIC_DECISION_ROWS[0], model, &control, &source, authority)
  binding := route.request.binding
  binding.expiry_ms = binding.start_ms + deadline
  public_decision_bind_all(&route, binding)
  route.limits.deadline_ms = deadline
  route.policy.permit.ceilings = route.limits
  route.launcher.permit.ceilings = route.limits
  route.workspace.permit.ceilings = route.limits
  _, reason := p.resolve_public_decision(route.request, route.policy, route.launcher, route.workspace, route.limits, authority)
  want := p.Decision_Reason.None if deadline == 60000 else p.Decision_Reason.Invalid
  testing.expect_value(t, reason, want)
 }

 route := public_decision_fixture(PUBLIC_DECISION_ROWS[0], model, &control, &source, authority)
 ticket := route.request.binding.ticket
 grant: p.Decision_Grant
 run: p.Decision_Run
 testing.expect_value(t, p.decision_issue_public(&grant, route, authority), p.Grant_Result.Ok)
 control.ticket.serial += 1
 testing.expect_value(t, p.decision_begin(&grant, &run, route), p.Grant_Result.Stale)
 testing.expect(t, grant.state == .Fresh && run == (p.Decision_Run{}))
 control.ticket = ticket
 testing.expect_value(t, p.decision_begin(&grant, &run, route), p.Grant_Result.Ok)
 testing.expect(t, p.decision_dispatch(&run, &grant, ticket, 101, .None))
 testing.expect(t, p.decision_send(&run, &grant, route, 102, .None))
 p.control_revoke(&control)
 testing.expect_value(t, p.decision_sample(&run, &grant, ticket, 103, .None), p.Stop_Cause.Revoked)
 testing.expect(t, !p.decision_finish(&run, &grant, ticket, {}, 104, .None))
 facts := p.Decision_Facts{returned = true, sends = 1, possible_write = true,
                           status = 200, usage = {present = true, input_tokens = 8}}
 testing.expect(t, p.decision_finish(&run, &grant, ticket, facts, 110, .Cancelled))
 testing.expect_value(t, run.receipt.cause, p.Stop_Cause.Revoked)
 testing.expect_value(t, run.receipt.verdict, p.Verdict.Stopped)
 testing.expect(t, run.receipt.unresolved && !run.receipt.usage.present && grant.state == .Spent)
}
