package main

import "core:mem"
import "core:os"
import q "../../../vendor/raven/quint-odin"

fault :: proc(detail: string) -> q.Decode_Error { return q.Decode_Fault{.Type_Mismatch, detail, 0} }

Runner :: struct {
 fixture: Fixture,
 accepted, reply: bool,
 selected: [2]i64,
}

decode_action :: proc(row: q.Record, a: mem.Allocator) -> (Input, q.Decode_Error) {
 return decode_input(row)
}

decode_expected :: proc(row: q.Record, a: mem.Allocator) -> (State, q.Decode_Error) {
 return decode_state(row)
}

apply_init :: proc(s: ^Runner, input: Input) -> bool {
 if input.op != "init" { return false }
 parent := getenv("TMPDIR")
 if parent == nil { return false }
 return fixture_open(&s.fixture, string(parent), context.allocator)
}

apply_step :: proc(s: ^Runner, input: Input) -> bool {
 if input.op == "init" { return false }
 if input.op == "pin" || input.op == "finish" {
  s.accepted, s.reply = selection_dispatch(&s.fixture, input, context.allocator)
  if input.op == "pin" && s.accepted {
   projection, ok := selection_projection(&s.fixture, int(input.writer), context.allocator)
   if !ok { return false }
   s.selected[input.writer] = projection.content
  }
  return true
 }
 observed, ok := observe(&s.fixture, false, false, context.allocator)
 if !ok { return false }
 // Exhaustion rejects new requests, while existing receipts still reach apply.
 if observed.commit >= 3 && !observed.receipts[input.writer][input.request].present {
  s.accepted = false; s.reply = false
  return true
 }
 s.accepted, s.reply = mutation(&s.fixture, input, context.allocator)
 return true
}

compare :: proc(s: ^Runner, expected: State, diffs: ^[dynamic]q.Field_Diff) -> bool {
 actual, valid := observe(&s.fixture, s.accepted, s.reply, context.allocator)
 if !valid { return false }
 ok := q.check_field(diffs, "accepted", expected.accepted, actual.accepted)
 ok = q.check_field(diffs, "reply", expected.reply, actual.reply) && ok
 ok = q.check_field(diffs, "counter", expected.counter, actual.commit) && ok
 for i in 0..<2 {
  row := actual.rows[i]
  ok = q.check_field(diffs, "row.seq", expected.rows[i].seq, row.seq) && ok
  ok = q.check_field(diffs, "row.live", expected.rows[i].live, row.live) && ok
  ok = q.check_field(diffs, "row.content", expected.rows[i].content, row.content) && ok
  ok = q.check_field(diffs, "history.length", len(expected.rows[i].history), row.history_len) && ok
  for j in 0..<min(len(expected.rows[i].history), row.history_len) {
   value, err := q.expect_int(expected.rows[i].history[j], i64)
   if err != nil { return false }
   ok = q.check_field(diffs, "history.value", value, row.history[j]) && ok
  }
  ok = q.check_field(diffs, "pin", expected.pins[i], actual.selections[i].pin) && ok
  ok = q.check_field(diffs, "selected", expected.selected[i], s.selected[i]) && ok
  for j in 0..<3 {
   ok = q.check_field(diffs, "receipt.present", expected.receipt_present[i][j], actual.receipts[i][j].present) && ok
   if expected.receipt_present[i][j] && actual.receipts[i][j].present {
    ok = q.check_field(diffs, "receipt.id", expected.receipts[i][j].id, actual.receipts[i][j].id) && ok
   }
  }
 }
 return ok
}

action_name :: proc(input: Input) -> string { return input.op }
cleanup :: proc(s: ^Runner) { fixture_close(&s.fixture) }
main :: proc() {
 driver := q.Driver(Runner, State, Input){name = "catalog", decode_action = decode_action, decode_expected = decode_expected, apply_init = apply_init, apply_step = apply_step, compare = compare, action_name = action_name, cleanup = cleanup}
 os.exit(q.run_cli(driver))
}
