#+test
package agentpolicy

import "core:fmt"
import "core:testing"

@(private)
decision_test_route :: proc(c: ^Control, source: ^Decision_Source, engine: Decision_Provider, operation: Decision_Operation) -> Decision_Route {
 path, suffix := decision_paths(engine, operation)
 base := fmt.tprintf("http://127.0.0.1:1234%s", path)
 ticket := Ticket{Attempt{1, 9, 2, 3, 4, 5}, 6}
 c.ticket = ticket
 b := Decision_Binding{
  destination = {engine = engine, operation = operation, mode = .Loopback, service = "test",
                 model = fmt.tprintf("%d", ticket.serial), base = base,
                 target = fmt.tprintf("%s%s", base, suffix), revision = 9},
  workspace_id = 7, ticket = ticket, start_ms = 10, expiry_ms = 20, control = c, source = source,
 }
 limits := Limits{10, 1024, 512, 1}
 permit := Decision_Permission{binding = b, exact_size = 9, operations = {.Decision}, ceilings = limits}
 return {
  request = {b, 9}, limits = limits,
  policy = {permit = permit, consent = true, revision = 3, launcher_id = 4, launcher_revision = 5, workspace_revision = 6},
  launcher = {permit = permit, id = 4, revision = 5, restricted = true},
  workspace = {permit = permit, id = 7, revision = 6, launcher_id = 4, isolated = true},
 }
}

@(test)
test_decision_authorities :: proc(t: ^testing.T) {
 control: Control
 source: Decision_Source
 for pair in ([3]struct{engine: Decision_Provider, op: Decision_Operation}{
  {.OpenRouter, .Decisions}, {.OpenRouter, .Extractions}, {.TypeSafe, .Decisions},
 }) {
  original := decision_test_route(&control, &source, pair.engine, pair.op)
  grant: Decision_Grant
  testing.expect_value(t, decision_issue(&grant, original), Grant_Result.Ok)
  for field in 0 ..< 13 {
   route := original
   switch field {
   case 0: route.policy.consent = false
   case 1: route.launcher.permit.operations = {}
   case 2: route.workspace.permit.operations += {.Turn}
   case 3: route.policy.permit.binding.digest[0] = 1
   case 4: route.request.binding.ticket.attempt.generation += 1
   case 5: route.request.binding.ticket.attempt.owner += 1
   case 6: route.request.binding.destination.revision += 1
   case 7: route.request.size += 1
   case 8: route.request.binding.destination.target = route.request.binding.destination.base
   case 9: route.workspace.permit.binding.source = nil
   case 10: route.limits.result_bytes -= 1
   case 11: route.workspace.allow_read = true
   case 12: route.policy.permit.binding.workspace_id += 1
   }
   run: Decision_Run
   saved := grant
   testing.expect_value(t, decision_begin(&grant, &run, route), Grant_Result.Stale)
   testing.expect_value(t, run.phase, Phase.Idle)
   testing.expect(t, !run.charged && run.receipt.ticket.serial == 0 && grant == saved)
  }
  copied := grant
  run: Decision_Run
  testing.expect_value(t, decision_begin(&copied, &run, original), Grant_Result.Invalid)
  testing.expect_value(t, decision_begin(&grant, &run, original), Grant_Result.Ok)
  ticket := original.request.binding.ticket
  testing.expect(t, decision_dispatch(&run, &grant, ticket, 11, .None))
  testing.expect(t, decision_send(&run, &grant, original, 11, .None))
  copied_run := run
  facts := Decision_Facts{returned = true, complete = true, clean = true, answer_valid = true, usage_valid = true, status = 200, sends = 1, usage = {present = true}}
  testing.expect(t, !decision_finish(&copied_run, &grant, ticket, facts, 12, .None))
  testing.expect(t, decision_finish(&run, &grant, ticket, facts, 13, .None))
  testing.expect_value(t, run.receipt.verdict, Verdict.Ok)
  testing.expect(t, !decision_finish(&run, &grant, ticket, facts, 14, .None))
 }
}
