package main

import "core:fmt"
import p "../../../odin/agentpolicy"

typed_control: p.Control
typed_source, foreign_source: p.Decision_Source
typed_grant: p.Decision_Grant
typed_run: p.Decision_Run
typed_route: p.Decision_Route
typed_model: [16]u8

reset_decision :: proc() {
 typed_grant = {}
 typed_run = {}
 ticket := p.Ticket{p.Attempt{1, 9, 2, 3, 4, 5}, 6}
 typed_control = {ticket = ticket}
 model := fmt.bprintf(typed_model[:], "%d", ticket.attempt.run)
 b := p.Decision_Binding{
  destination = {.OpenRouter, .Decisions, .Loopback, .Other, "fixture", model,
                 "http://127.0.0.1:12/api", "http://127.0.0.1:12/api/alpha/decisions", 1},
  ticket = ticket, workspace_id = 7, start_ms = 100, expiry_ms = 110,
  control = &typed_control, source = &typed_source,
 }
 limits := p.Limits{10, 1024, 512, 1}
 permission := p.Decision_Permission{binding = b, exact_size = 9, operations = {.Decision}, ceilings = limits}
 typed_route = {
  request = {b, 9}, limits = limits,
  policy = {permit = permission, consent = true, revision = 1, launcher_id = 1, launcher_revision = 1, workspace_revision = 1},
  launcher = {permit = permission, id = 1, revision = 1, restricted = true},
  workspace = {permit = permission, id = 7, revision = 1, launcher_id = 1, isolated = true},
 }
 assert(p.decision_issue(&typed_grant, typed_route) == .Ok)
}

decision_replay_input :: proc(op: string) -> bool {
 ticket := typed_route.request.binding.ticket
 switch op {
 case "init":
  reset_decision()
 case "begin":
  return p.decision_begin(&typed_grant, &typed_run, typed_route) == .Ok
 case "dispatch":
  return p.decision_dispatch(&typed_run, &typed_grant, ticket, 101, .None)
 case "send":
  return p.decision_send(&typed_run, &typed_grant, typed_route, 102, .None)
 case "revoke":
  return p.decision_stop(&typed_run, &typed_grant, ticket, .Revoked)
 case "cancel":
  return p.decision_stop(&typed_run, &typed_grant, ticket, .Cancelled)
 case "bad_digest", "bad_generation", "bad_suffix", "foreign_source":
  candidate := typed_route
  switch op {
  case "bad_digest": candidate.workspace.permit.binding.digest[0] = 1
  case "bad_generation": candidate.launcher.permit.binding.ticket.attempt.generation += 1
  case "foreign_source": candidate.policy.permit.binding.source = &foreign_source
  case "bad_suffix":
   target := "http://127.0.0.1:12/api/alpha/decisionX"
   candidate.request.binding.destination.target = target
   candidate.policy.permit.binding.destination.target = target
   candidate.launcher.permit.binding.destination.target = target
   candidate.workspace.permit.binding.destination.target = target
  }
  _, reason := p.resolve_decision(candidate.request, candidate.policy, candidate.launcher, candidate.workspace, candidate.limits)
  return reason == .None
 case "copied_grant":
  copied := typed_grant
  local_run: p.Decision_Run
  return p.decision_begin(&copied, &local_run, typed_route) == .Ok
 case "finish", "partial_return", "refused_return", "early_return", "stale_return", "expire_commit", "backwards_commit":
  facts := p.Decision_Facts{returned = true, complete = true, clean = true, answer_valid = true, usage_valid = true,
                           status = 200, sends = u32(typed_run.sent), usage = {present = true}}
  now: u64 = 103
  switch op {
  case "partial_return":
   facts.complete = false
   facts.clean = false
   facts.possible_write = typed_run.sent
  case "refused_return":
   facts.failure = .Refused
  case "early_return":
   facts.returned = false
  case "stale_return":
   ticket.attempt.owner += 1
  case "expire_commit":
   now = 110
  case "backwards_commit":
   now = 99
  }
  return p.decision_finish(&typed_run, &typed_grant, ticket, facts, now, .None)
 case:
  bad(op)
 }
 return false
}

decision_replay :: proc(op: string) {
 accepted := decision_replay_input(op)
 receipted := typed_run.receipt.ticket.serial != 0
 fmt.print("{")
 fmt.printf("\"phase\":\"%s\",\"grant\":\"%s\",\"reservations\":%d,\"dispatches\":%d,\"sends\":%d,",
            lower(typed_run.phase), lower(typed_grant.state), int(typed_run.ticket.serial != 0),
            int(typed_run.charged), int(typed_run.sent))
 fmt.printf("\"ticket\":%d,\"cause\":\"%s\",\"receipts\":%d,\"published\":%v,\"uncertain\":%v,\"accepted\":%v",
            typed_run.ticket.serial, lower(typed_run.cause), int(receipted), typed_run.receipt.verdict == .Ok,
            typed_run.receipt.unresolved, accepted)
 fmt.println("}")
}
