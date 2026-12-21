package main

import q "../../../vendor/raven/quint-odin"

// Input is borrowed from the ITF row and must not outlive its trace.
Input :: struct {
 op: string,
 id, writer, authority, base, value, request: i64,
 lost: bool,
}

decode_input :: proc(row: q.Record) -> (input: Input, err: q.Decode_Error) {
 record := q.expect_record(q.field_value(row, "input")) or_return
 q.require_exact_fields(record, {"op", "id", "writer", "authority", "base", "value", "request", "lost"}) or_return
 input.op = q.expect_string(q.field_value(record, "op")) or_return
 input.id = q.expect_int(q.field_value(record, "id"), i64) or_return
 input.writer = q.expect_int(q.field_value(record, "writer"), i64) or_return
 input.authority = q.expect_int(q.field_value(record, "authority"), i64) or_return
 input.base = q.expect_int(q.field_value(record, "base"), i64) or_return
 input.value = q.expect_int(q.field_value(record, "value"), i64) or_return
 input.request = q.expect_int(q.field_value(record, "request"), i64) or_return
 input.lost = q.expect_bool(q.field_value(record, "lost")) or_return
 switch input.op {
 case "init", "create", "update", "delete", "restore", "pin", "finish":
 case: return {}, fault("unknown operation")
 }
 if input.id < 0 || input.id > 1 || input.writer < 0 || input.writer > 1 ||
    input.authority < 1 || input.authority > 2 || input.base < 0 || input.base > 3 ||
    input.value < 0 || input.value > 2 || input.request < 0 || input.request > 2 {
  return {}, fault("input outside model alphabet")
 }
 return
}

// Row borrows the history values from the trace and expires with it.
Row :: struct {
 seq: i64,
 live: bool,
 content: i64,
 history: q.List,
}

decode_row :: proc(value: q.Value) -> (row: Row, err: q.Decode_Error) {
 record := q.expect_record(value) or_return
 q.require_exact_fields(record, {"seq", "live", "content", "history"}) or_return
 row.seq = q.expect_int(q.field_value(record, "seq"), i64) or_return
 row.live = q.expect_bool(q.field_value(record, "live")) or_return
 row.content = q.expect_int(q.field_value(record, "content"), i64) or_return
 row.history = q.expect_list(q.field_value(record, "history")) or_return
 for item in row.history {
  _ = q.expect_int(item, i64) or_return
 }
 return
}

// Receipt is borrowed from the trace; op must not outlive the trace.
Receipt :: struct {
 writer, request, id, base, value: i64,
 op: string,
}

decode_receipt :: proc(value: q.Value) -> (receipt: Receipt, err: q.Decode_Error) {
 record := q.expect_record(value) or_return
 q.require_exact_fields(record, {"writer", "request", "id", "base", "value", "op"}) or_return
 receipt.writer = q.expect_int(q.field_value(record, "writer"), i64) or_return
 receipt.request = q.expect_int(q.field_value(record, "request"), i64) or_return
 receipt.id = q.expect_int(q.field_value(record, "id"), i64) or_return
 receipt.base = q.expect_int(q.field_value(record, "base"), i64) or_return
 receipt.value = q.expect_int(q.field_value(record, "value"), i64) or_return
 receipt.op = q.expect_string(q.field_value(record, "op")) or_return
 return
}
