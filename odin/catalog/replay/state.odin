package main

import q "../../../vendor/raven/quint-odin"

// State borrows its rows and receipt strings from the trace.
State :: struct {
 input: Input,
 rows: [2]Row,
 pins, selected: [2]i64,
 receipts: [2][3]Receipt,
 receipt_present: [2][3]bool,
 counter: i64,
 accepted, reply: bool,
}

decode_state :: proc(record: q.Record) -> (state: State, err: q.Decode_Error) {
 q.require_exact_fields(record, {"input", "rows", "pins", "selected", "receipts", "counter", "accepted", "reply"}) or_return
 state.input = decode_input(record) or_return
 rows := q.expect_map(q.field_value(record, "rows")) or_return
 if len(rows) != 2 { return {}, fault("rows must contain two entries") }
 seen: [2]bool
 for entry in rows {
  key := q.expect_int(entry.key, i64) or_return
  if key < 0 || key >= 2 || seen[key] { return {}, fault("invalid rows key") }
  seen[key] = true
  state.rows[key] = decode_row(entry.value) or_return
 }
 for name in ([2]string{"pins", "selected"}) {
  entries := q.expect_map(q.field_value(record, name)) or_return
  if len(entries) != 2 { return {}, fault("map must contain two entries") }
  seen = {}
  for entry in entries {
   key := q.expect_int(entry.key, i64) or_return
   if key < 0 || key >= 2 || seen[key] { return {}, fault("invalid map key") }
   seen[key] = true
   value := q.expect_int(entry.value, i64) or_return
   if name == "pins" { state.pins[key] = value } else { state.selected[key] = value }
  }
 }
 receipts := q.expect_set(q.field_value(record, "receipts")) or_return
 for item in receipts {
  receipt := decode_receipt(item) or_return
  if receipt.writer < 0 || receipt.writer >= 2 || receipt.request < 0 || receipt.request >= 3 || state.receipt_present[receipt.writer][receipt.request] { return {}, fault("invalid receipt key") }
  state.receipt_present[receipt.writer][receipt.request] = true
  state.receipts[receipt.writer][receipt.request] = receipt
 }
 state.counter = q.expect_int(q.field_value(record, "counter"), i64) or_return
 state.accepted = q.expect_bool(q.field_value(record, "accepted")) or_return
 state.reply = q.expect_bool(q.field_value(record, "reply")) or_return
 return
}
