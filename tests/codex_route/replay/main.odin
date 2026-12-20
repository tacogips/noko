package main

import "core:mem"
import "core:fmt"

import "core:os"

import q "../../../vendor/raven/quint-odin"
import aicli "../../../odin/aicli"
import cliargs "../../../odin/cliargs"

Input :: struct { consent, claude, codex, supported, valid: bool, effort: string }
Action :: struct { op: string, input: Input }
Expected :: struct { decision, reason, route, effort: string }
State :: struct { actual: Expected, items: [aicli.RUN_ITEMS]cliargs.Item }
FIELDS := [?]string{"input", "op", "decision", "reason", "route", "effort"}
INPUT_FIELDS := [?]string{"consent", "claude", "codex", "supported", "valid", "effort"}
str :: proc(r: q.Record, key: string) -> (string, q.Decode_Error) { return q.expect_string(q.field_value(r, key)) }
boolean :: proc(r: q.Record, key: string) -> (bool, q.Decode_Error) { return q.expect_bool(q.field_value(r, key)) }
decode_action :: proc(row: q.Record, a: mem.Allocator) -> (x: Action, err: q.Decode_Error) {
 q.require_exact_fields(row, FIELDS[:]) or_return
 x.op = str(row, "op") or_return
 r := q.expect_record(q.field_value(row, "input")) or_return
 q.require_exact_fields(r, INPUT_FIELDS[:]) or_return
 x.input.consent = boolean(r, "consent") or_return
 x.input.claude = boolean(r, "claude") or_return
 x.input.codex = boolean(r, "codex") or_return
 x.input.supported = boolean(r, "supported") or_return
 x.input.valid = boolean(r, "valid") or_return
 x.input.effort = str(r, "effort") or_return
 return
}
decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (x: Expected, err: q.Decode_Error) {
 x.decision = str(row, "decision") or_return
 x.reason = str(row, "reason") or_return
 x.route = str(row, "route") or_return
 x.effort = str(row, "effort") or_return
 return
}
init :: proc(s: ^State, x: Action) -> bool { if x.op != "init" { return false }; s.actual = {}; return true }
step :: proc(s: ^State, x: Action) -> bool {
 if x.op != "select" && x.op != "reject" { return false }
 i := x.input
 args: [dynamic]string
 defer delete(args)
 append(&args, "ai", "run")
 if i.consent { append(&args, "--authorize-launch") }
 if i.claude { append(&args, "--claude", "/claude") }
 if i.codex { append(&args, "--codex", "/codex") }
 if !i.supported && i.consent && i.claude != i.codex { append(&args, "--unsupported-provider", "/provider") }
 append(&args, "--workdir", "/work")
 append(&args, "--home", "/home")
 if i.codex { append(&args, "--trusted-profile") }
 if i.valid { append(&args, "--model", "gpt-5") } else { append(&args, "--model", "") }
 if i.effort != "missing" { append(&args, "--effort", i.effort) }
 append(&args, "--", "hello")
 d := aicli.decide(args[:], s.items[:])
 s.actual = {}
 if d.kind == .Run {
  s.actual.decision = "select"
  if d.request.route == .Codex { s.actual.route = "codex"; s.actual.effort = effort_name(d.request.effort) } else { s.actual.route = "claude" }
 } else {
  s.actual.decision = "reject"
  #partial switch d.stop {
  case .Consent_Required: s.actual.reason = "consent"
  case .Route_Conflict, .Executable_Required: s.actual.reason = "route"
  case .Syntax:
   if d.diag.code == .Unknown_Option { s.actual.reason = "unsupported" } else { s.actual.reason = "syntax" }
  case: s.actual.reason = "invalid"
  }
 }
 return true
}
effort_name :: proc(e: $T) -> string {
 switch fmt.tprintf("%v", e) {
 case "None": return "none"
 case "Low": return "low"
 case "Medium": return "medium"
 case "High": return "high"
 case "XHigh": return "xhigh"
 case "Max": return "max"
 }
 return ""
}
compare :: proc(s: ^State, e: Expected, diffs: ^[dynamic]q.Field_Diff) -> bool {
 ok := q.check_field(diffs, "decision", e.decision, s.actual.decision)
 ok = q.check_field(diffs, "route", e.route, s.actual.route) && ok
 ok = q.check_field(diffs, "effort", e.effort, s.actual.effort) && ok
 ok = q.check_field(diffs, "reason", e.reason, s.actual.reason) && ok
 return ok
}
action_name :: proc(a: Action) -> string { return a.op }
main :: proc() { os.exit(q.run_cli(q.Driver(State, Expected, Action){name = "selection", decode_action = decode_action, decode_expected = decode_expected, apply_init = init, apply_step = step, compare = compare, action_name = action_name})) }
