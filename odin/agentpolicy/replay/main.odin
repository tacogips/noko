package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import policy ".."
import agent "../../../vendor/miko/agent"

// Full-schema traces only: every step records inputs and all observables.
FIELDS := [?]string{"phase", "grant_state", "charged", "published", "spent", "usage", "unresolved", "cleanup_failed", "cause", "verdict", "accepted", "events", "bytes", "dispatches", "finishes", "stutter_ok", "op", "owner", "serial", "returned", "valid", "nbytes"}
VARS := [?]string{"s"}
Action :: struct { op: string, owner, serial: i64, returned, valid: bool, nbytes: i64 }
Expected :: struct {
 phase, grant_state, cause, verdict: string,
 charged, published, spent, usage, unresolved, cleanup_failed, accepted, stutter_ok: bool,
 events, bytes, dispatches, finishes: i64,
}
State :: struct {
 grant: policy.Grant,
 run: policy.Lifecycle,
 control: policy.Control,
 ticket: policy.Ticket,
 route: policy.Route,
 dispatches, finishes: i64,
 last_accepted: bool,
 frozen_ok: bool,
}
Observables :: struct {
 phase: policy.Phase,
 grant_state: policy.Grant_State,
 charged, published, usage, unresolved, cleanup_failed: bool,
 cause: policy.Stop_Cause,
 verdict: policy.Verdict,
 events: u32,
 bytes: u64,
}

record :: proc(row: q.Record) -> (out: q.Record, err: q.Decode_Error) {
 q.require_exact_fields(row, VARS[:]) or_return
 rec := q.expect_record(q.field_value(row, "s")) or_return
 q.require_exact_fields(rec, FIELDS[:]) or_return
 return rec, nil
}
decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
 _ = a
 rec := record(row) or_return
 act.op = q.expect_string(q.field_value(rec, "op")) or_return
 act.owner = q.expect_int(q.field_value(rec, "owner"), i64) or_return
 act.serial = q.expect_int(q.field_value(rec, "serial"), i64) or_return
 act.returned = q.expect_bool(q.field_value(rec, "returned")) or_return
 act.valid = q.expect_bool(q.field_value(rec, "valid")) or_return
 act.nbytes = q.expect_int(q.field_value(rec, "nbytes"), i64) or_return
 switch act.op {
 case "init", "begin", "dispatch", "stop", "invalid_event", "permission", "sink_closed", "event", "finish", "finish_stopped", "finish_usage", "finish_unknown", "finish_invalid_usage", "finish_cleanup", "finish_refusal", "finish_truncated", "finish_unverified", "finish_tool", "finish_oom", "finish_primary", "finish_contract0", "finish_contract2":
 case: return {}, q.Decode_Fault{.Type_Mismatch, "unknown operation", 0}
 }
 return
}
decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
 _ = a
 rec := record(row) or_return
 e.phase = q.expect_string(q.field_value(rec, "phase")) or_return
 e.grant_state = q.expect_string(q.field_value(rec, "grant_state")) or_return
 e.cause = q.expect_string(q.field_value(rec, "cause")) or_return
 e.verdict = q.expect_string(q.field_value(rec, "verdict")) or_return
 e.charged = q.expect_bool(q.field_value(rec, "charged")) or_return
 e.published = q.expect_bool(q.field_value(rec, "published")) or_return
 e.spent = q.expect_bool(q.field_value(rec, "spent")) or_return
 e.usage = q.expect_bool(q.field_value(rec, "usage")) or_return
 e.unresolved = q.expect_bool(q.field_value(rec, "unresolved")) or_return
 e.cleanup_failed = q.expect_bool(q.field_value(rec, "cleanup_failed")) or_return
 e.accepted = q.expect_bool(q.field_value(rec, "accepted")) or_return
 e.stutter_ok = q.expect_bool(q.field_value(rec, "stutter_ok")) or_return
 e.events = q.expect_int(q.field_value(rec, "events"), i64) or_return
 e.bytes = q.expect_int(q.field_value(rec, "bytes"), i64) or_return
 e.dispatches = q.expect_int(q.field_value(rec, "dispatches"), i64) or_return
 e.finishes = q.expect_int(q.field_value(rec, "finishes"), i64) or_return
 return
}
apply_init :: proc(s: ^State, act: Action) -> bool {
 if act.op != "init" { return false }
 // Tiny caps so the event-count bound and byte bound are both reachable.
 caps := policy.Limits{10000, 3, 3, 2}
 r := policy.Request{attempt = {1, 2, 1, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := policy.resolve(r, p, l, w, caps)
 if reason != .None || policy.grant_issue(&s.grant, route, 42) != .Ok { return false }
 s.route = route
 s.ticket = {r.attempt, 42}
 s.control = policy.Control{ticket = s.ticket}
 s.last_accepted = true
 s.frozen_ok = true
 return true
}
observe :: proc(s: ^State) -> Observables {
 return {s.run.phase, s.grant.state, s.run.charged, s.run.published, s.run.usage_committed, s.run.unresolved, s.run.cleanup_failed, s.run.cause, s.run.verdict, s.run.events, s.run.bytes}
}
apply_step :: proc(s: ^State, act: Action) -> bool {
 before := observe(s)
 ticket := s.ticket
 ticket.attempt.owner = u64(act.owner)
 ticket.serial = u64(act.serial)
 accepted := false
 is_finish := false
 switch act.op {
 case "begin":
  if ticket == s.ticket { accepted = policy.controlled_begin(&s.grant, &s.run, &s.control, s.route, 42) == .Ok }
 case "dispatch":
  accepted = policy.lifecycle_dispatch(&s.run, ticket)
  if accepted { s.dispatches += 1 }
 case "stop": accepted = policy.lifecycle_stop(&s.run, ticket, .Cancelled)
 case "event": accepted = policy.lifecycle_observe(&s.run, ticket, u64(act.nbytes), false, false, false)
 case "permission": accepted = policy.lifecycle_observe(&s.run, ticket, 0, true, false, false)
 case "sink_closed": accepted = policy.lifecycle_observe(&s.run, ticket, 0, false, false, true)
 case "invalid_event": accepted = policy.lifecycle_observe(&s.run, ticket, 0, false, true, false)
 case "finish", "finish_usage", "finish_unknown", "finish_invalid_usage", "finish_cleanup", "finish_refusal", "finish_truncated", "finish_unverified", "finish_tool", "finish_oom", "finish_primary", "finish_contract0", "finish_contract2", "finish_stopped":
  is_finish = true
  facts := policy.Finish_Facts{returned = act.returned, attempts = 1, stop_class = .End_Turn, output_valid = act.valid, usage_valid = true}
  switch act.op {
  case "finish_usage": facts.usage_present = true
  case "finish_unknown": facts.unknown_outcome = true
  case "finish_invalid_usage": facts.usage_valid = false
  case "finish_cleanup": facts.close = agent.Error_Kind.Process
  case "finish_refusal": facts.stop_class = .Refusal
  case "finish_truncated": facts.stop_class = .Max_Tokens
  case "finish_unverified": facts.stop_class = .Unknown
  case "finish_tool": facts.stop_class = .Tool_Use
  case "finish_oom": facts.result_out_of_memory = true
  case "finish_primary": facts.primary = agent.Error_Kind.Process
  case "finish_contract0": facts.attempts = 0
  case "finish_contract2": facts.attempts = 2
  case "finish_stopped": facts.final_stop = .Timeout
  }
  accepted = policy.grant_finish(&s.grant, &s.run, ticket, facts)
  if accepted { s.finishes += 1 }
 case: return false
 }
 _ = is_finish
 if before.phase == .Done && observe(s) != before { s.frozen_ok = false }
 s.last_accepted = accepted
 return true
}
phase_name :: proc(p: policy.Phase) -> string {
 switch p {
 case .Idle: return "Idle"
 case .Held: return "Held"
 case .Running: return "Running"
 case .Stopping: return "Stopping"
 case .Done: return "Done"
 }
 return "?"
}
grant_state_name :: proc(g: policy.Grant_State) -> string {
 switch g {
 case .Invalid: return "Invalid"
 case .Fresh: return "Fresh"
 case .Held: return "Held"
 case .Spent: return "Spent"
 }
 return "?"
}
cause_name :: proc(c: policy.Stop_Cause) -> string {
 switch c {
 case .None: return "None"
 case .Revoked: return "Revoked"
 case .Cancelled: return "Cancelled"
 case .Timeout: return "Timeout"
 case .Permission_Denied: return "Permission_Denied"
 case .Protocol: return "Protocol"
 case .Limit: return "Limit"
 case .Sink_Closed: return "Sink_Closed"
 }
 return "?"
}
verdict_name :: proc(v: policy.Verdict) -> string {
 switch v {
 case .None: return "None"
 case .Ok: return "Ok"
 case .Stopped: return "Stopped"
 case .Contract_Violation: return "Contract_Violation"
 case .Out_Of_Memory: return "Out_Of_Memory"
 case .Cancelled: return "Cancelled"
 case .Empty_Response: return "Empty_Response"
 case .Protocol: return "Protocol"
 case .Process: return "Process"
 case .Transport: return "Transport"
 case .Driver_Failed: return "Driver_Failed"
 case .Cleanup_Failed: return "Cleanup_Failed"
 case .Truncated: return "Truncated"
 case .Refused: return "Refused"
 case .Tool_Stop: return "Tool_Stop"
 case .Unverified: return "Unverified"
 case .Invalid_Result: return "Invalid_Result"
 case .Invalid_Usage: return "Invalid_Usage"
 }
 return "?"
}
compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
 ok := q.check_field(diffs, "phase", e.phase, phase_name(s.run.phase))
 ok = q.check_field(diffs, "grant_state", e.grant_state, grant_state_name(s.grant.state)) && ok
 ok = q.check_field(diffs, "charged", e.charged, s.run.charged) && ok
 ok = q.check_field(diffs, "published", e.published, s.run.published) && ok
 ok = q.check_field(diffs, "spent", e.spent, s.grant.state == .Spent) && ok
 ok = q.check_field(diffs, "cause", e.cause, cause_name(s.run.cause)) && ok
 ok = q.check_field(diffs, "verdict", e.verdict, verdict_name(s.run.verdict)) && ok
 ok = q.check_field(diffs, "cleanup_failed", e.cleanup_failed, s.run.cleanup_failed) && ok
 ok = q.check_field(diffs, "accepted", e.accepted, s.last_accepted) && ok
 ok = q.check_field(diffs, "usage", e.usage, s.run.usage_committed) && ok
 ok = q.check_field(diffs, "unresolved", e.unresolved, s.run.unresolved) && ok
 ok = q.check_field(diffs, "events", e.events, i64(s.run.events)) && ok
 ok = q.check_field(diffs, "bytes", e.bytes, i64(s.run.bytes)) && ok
 ok = q.check_field(diffs, "dispatches", e.dispatches, s.dispatches) && ok
 ok = q.check_field(diffs, "finishes", e.finishes, s.finishes) && ok
 ok = q.check_field(diffs, "stutter_ok", e.stutter_ok, s.frozen_ok) && ok
 return ok
}
action_name :: proc(a: Action) -> string { return a.op }
main :: proc() {
 driver := q.Driver(State, Expected, Action){name = "agentpolicy", decode_action = decode_action, decode_expected = decode_expected, apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name}
 os.exit(q.run_cli(driver))
}
