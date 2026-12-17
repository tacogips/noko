package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"
import policy ".."
import agent "../../../vendor/miko/agent"

FIELDS := [?]string{"usage", "unresolved", "phase", "charged", "published", "spent", "stopped", "events", "bytes", "op", "owner", "returned", "valid"}
EVENT_FIELDS := [?]string{"phase", "charged", "published", "spent", "stopped", "events", "bytes", "op", "owner", "returned", "valid"}
LEGACY_FIELDS := [?]string{"phase", "charged", "published", "spent", "stopped", "op", "owner", "returned", "valid"}
VARS := [?]string{"s"}
Action :: struct { op: string, owner, returned, valid: bool }
Expected :: struct { phase: string, charged, published, spent, stopped: bool, events, bytes: i64, usage, unresolved, has_accounting: bool }
State :: struct { grant: policy.Grant, run: policy.Lifecycle, ticket: policy.Ticket }

record :: proc(row: q.Record) -> (out: q.Record, err: q.Decode_Error) {
 q.require_exact_fields(row, VARS[:]) or_return
 rec := q.expect_record(q.field_value(row, "s")) or_return
 if q.require_exact_fields(rec, FIELDS[:]) != nil {
  if q.require_exact_fields(rec, EVENT_FIELDS[:]) != nil { q.require_exact_fields(rec, LEGACY_FIELDS[:]) or_return }
 }
 return rec, nil
}
decode_action :: proc(row: q.Record, a: mem.Allocator) -> (act: Action, err: q.Decode_Error) {
 _ = a
 rec := record(row) or_return
 act.op = q.expect_string(q.field_value(rec, "op")) or_return
 act.owner = q.expect_bool(q.field_value(rec, "owner")) or_return
 act.returned = q.expect_bool(q.field_value(rec, "returned")) or_return
 act.valid = q.expect_bool(q.field_value(rec, "valid")) or_return
 if act.op != "init" && act.op != "dispatch" && act.op != "stop" && act.op != "invalid_event" && act.op != "permission" && act.op != "sink_closed" && act.op != "event" && act.op != "finish" && act.op != "finish_stopped" && act.op != "finish_usage" && act.op != "finish_unknown" && act.op != "finish_invalid_usage" && act.op != "finish_cleanup" && act.op != "finish_refusal" && act.op != "finish_truncated" && act.op != "finish_unverified" && act.op != "finish_tool" { return {}, q.Decode_Fault{.Type_Mismatch, "unknown operation", 0} }
 return
}
decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (e: Expected, err: q.Decode_Error) {
 _ = a
 rec := record(row) or_return
 e.phase = q.expect_string(q.field_value(rec, "phase")) or_return
 e.charged = q.expect_bool(q.field_value(rec, "charged")) or_return
 e.published = q.expect_bool(q.field_value(rec, "published")) or_return
 e.spent = q.expect_bool(q.field_value(rec, "spent")) or_return
 e.stopped = q.expect_bool(q.field_value(rec, "stopped")) or_return
 if q.require_exact_fields(rec, FIELDS[:]) == nil {
  e.has_accounting = true
  e.usage = q.expect_bool(q.field_value(rec, "usage")) or_return
  e.unresolved = q.expect_bool(q.field_value(rec, "unresolved")) or_return
 }
 if e.has_accounting || q.require_exact_fields(rec, EVENT_FIELDS[:]) == nil {
  e.events = q.expect_int(q.field_value(rec, "events"), i64) or_return
  e.bytes = q.expect_int(q.field_value(rec, "bytes"), i64) or_return
 }
 return
}
apply_init :: proc(s: ^State, act: Action) -> bool {
 if act.op != "init" { return false }
 caps := policy.Limits{300000, 1048576, 65536, 4096}
 r := policy.Request{attempt = {1, 2, 3, 4, 5, 6}, vendor = "codex", model = "model-1", prompt = "hello", workspace_id = 10, operation = .Turn, output = .Text, permission = .Deny_All}
 l := policy.Launcher{id = 20, revision = 3, vendor = r.vendor, model = r.model, executable = "/bin/codex", restricted_profile = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 w := policy.Workspace{id = 10, revision = 4, launcher_id = 20, cwd = "/work", home = "/work/home", codex_home = "/work/codex", isolated = true, allow_launch = true, allow_read = true, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 p := policy.Policy{consent = true, revision = 1, request = r, launcher_id = 20, launcher_revision = 3, workspace_revision = 4, executable = l.executable, cwd = w.cwd, home = w.home, codex_home = w.codex_home, operations = {.Turn}, outputs = {.Text}, ceilings = caps}
 route, reason := policy.resolve(r, p, l, w, caps)
 if reason != .None || policy.grant_issue(&s.grant, route, 42) != .Ok || policy.grant_begin(&s.grant, &s.run, route, 42) != .Ok { return false }
 s.ticket = {r.attempt, 42}
 return true
}
apply_step :: proc(s: ^State, act: Action) -> bool {
 ticket := s.ticket
 if !act.owner { ticket.attempt.owner += 1 }
 switch act.op {
 case "dispatch": _ = policy.lifecycle_dispatch(&s.run, ticket)
 case "stop": _ = policy.lifecycle_stop(&s.run, ticket, .Cancelled)
 case "event": _ = policy.lifecycle_observe(&s.run, ticket, 1048576, false, false, false)
 case "permission": _ = policy.lifecycle_observe(&s.run, ticket, 0, true, false, false)
 case "sink_closed": _ = policy.lifecycle_observe(&s.run, ticket, 0, false, false, true)
 case "invalid_event": _ = policy.lifecycle_observe(&s.run, ticket, 0, false, true, false)
 case "finish": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .End_Turn, output_valid = act.valid, usage_valid = true})
 case "finish_usage": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .End_Turn, output_valid = act.valid, usage_valid = true, usage_present = true})
 case "finish_unknown": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .End_Turn, output_valid = act.valid, usage_valid = true, unknown_outcome = true})
 case "finish_invalid_usage": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .End_Turn, output_valid = act.valid, usage_valid = false})
 case "finish_cleanup": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .End_Turn, output_valid = act.valid, usage_valid = true, close = agent.Error_Kind.Process})
 case "finish_refusal": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .Refusal, output_valid = act.valid, usage_valid = true})
 case "finish_truncated": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .Max_Tokens, output_valid = act.valid, usage_valid = true})
 case "finish_unverified": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .Unknown, output_valid = act.valid, usage_valid = true})
 case "finish_tool": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .Tool_Use, output_valid = act.valid, usage_valid = true})
 case "finish_stopped": _ = policy.grant_finish(&s.grant, &s.run, ticket, {returned = act.returned, attempts = 1, stop_class = .End_Turn, output_valid = act.valid, usage_valid = true, final_stop = .Timeout})
 case: return false
 }
 return true
}
compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
 phase := "?"
 #partial switch s.run.phase { case .Held: phase = "Held"; case .Running: phase = "Running"; case .Stopping: phase = "Stopping"; case .Done: phase = "Done"; case: }
 ok := q.check_field(diffs, "phase", e.phase, phase)
 ok = q.check_field(diffs, "charged", e.charged, s.run.charged) && ok
 ok = q.check_field(diffs, "published", e.published, s.run.published) && ok
 ok = q.check_field(diffs, "spent", e.spent, s.grant.state == .Spent) && ok
 ok = q.check_field(diffs, "stopped", e.stopped, s.run.cause != .None) && ok
 ok = q.check_field(diffs, "events", e.events, i64(s.run.events)) && ok
 ok = q.check_field(diffs, "bytes", e.bytes, i64(s.run.bytes)) && ok
 if e.has_accounting {
  ok = q.check_field(diffs, "usage", e.usage, s.run.usage_committed) && ok
  ok = q.check_field(diffs, "unresolved", e.unresolved, s.run.unresolved) && ok
 }
 return ok
}
action_name :: proc(a: Action) -> string { return a.op }
main :: proc() {
 driver := q.Driver(State, Expected, Action){name = "agentpolicy", decode_action = decode_action, decode_expected = decode_expected, apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name}
 os.exit(q.run_cli(driver))
}
