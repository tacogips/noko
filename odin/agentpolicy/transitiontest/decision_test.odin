#+test
package transitiontest

import "core:fmt"
import "core:testing"
import p ".."

@(test)
test_decision_sticky_stop_and_physical_return :: proc(t: ^testing.T) {
 ticket := p.Ticket{p.Attempt{1, 2, 3, 4, 5, 6}, 1}
 control := p.Control{ticket = ticket}
 source: p.Decision_Source
 b := p.Decision_Binding{
  destination = {.OpenRouter, .Decisions, .Loopback, .Other, "fixture", fmt.tprintf("%d", ticket.serial),
                  "http://127.0.0.1:12/api", "http://127.0.0.1:12/api/alpha/decisions", 1},
  ticket = ticket, workspace_id = 7, start_ms = 100, expiry_ms = 110, control = &control, source = &source,
 }
 limits := p.Limits{10, 1024, 512, 1}
 permission := p.Decision_Permission{binding = b, exact_size = 1, operations = {.Decision}, ceilings = limits}
 route := p.Decision_Route{
  request = {b, 1}, limits = limits,
  policy = {permit = permission, consent = true, revision = 1, launcher_id = 1, launcher_revision = 1, workspace_revision = 1},
  launcher = {permit = permission, id = 1, revision = 1, restricted = true},
  workspace = {permit = permission, id = 7, revision = 1, launcher_id = 1, isolated = true},
 }
 causes := [3]p.Stop_Cause{.Revoked, .Cancelled, .Timeout}
 for scenario in 0 ..< 3 {
  grant: p.Decision_Grant
  run: p.Decision_Run
  testing.expect_value(t, p.decision_issue(&grant, route), p.Grant_Result.Ok)
  testing.expect_value(t, p.decision_begin(&grant, &run, route), p.Grant_Result.Ok)
  if scenario == 0 {
   testing.expect(t, !p.decision_dispatch(&run, &grant, ticket, 100, .Revoked))
  } else {
   testing.expect(t, p.decision_dispatch(&run, &grant, ticket, 101, .None))
   testing.expect(t, p.decision_send(&run, &grant, route, 101, .None))
   testing.expect(t, !p.decision_finish(&run, &grant, ticket, {}, 102, .None))
  }
  if scenario == 1 {
   testing.expect(t, p.decision_stop(&run, &grant, ticket, .Cancelled))
   testing.expect(t, !p.decision_stop(&run, &grant, ticket, .Revoked))
  }
  facts := p.Decision_Facts{returned = true, complete = true, clean = true, answer_valid = true, usage_valid = true,
                            status = 200, sends = u32(scenario != 0), usage = {present = true, input_tokens = 8}}
  testing.expect(t, p.decision_finish(&run, &grant, ticket, facts, 110, .None))
  testing.expect_value(t, run.receipt.cause, causes[scenario])
  testing.expect_value(t, run.receipt.verdict, p.Verdict.Stopped)
  testing.expect(t, !run.receipt.usage.present)
 }
}
