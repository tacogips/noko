package httpturns

import "core:mem"
import "core:strings"
import wire "../../vendor/miko/wire"

@(private)
scalar_offsets :: proc(state: string, a: mem.Allocator) -> ([]int, bool) {
 offsets, err := make([]int, len(state) + 1, a)
 if err != nil { return nil, false }
 n := 0
 // state has already been validated as UTF-8.
 for _, i in state {
  offsets[n] = i
  n += 1
 }
 offsets[n] = len(state)
 return offsets[:n+1], true // arena owned
}

@(private)
valid_span :: proc(state: string, offsets: []int, value, span: wire.Json) -> bool {
 if value.kind != .String || strings.contains(value.text, LOOPBACK_TOKEN) ||
    span.kind != .Array || len(span.items) != 2 { return false }
 start, end := span.items[0], span.items[1]
 return start.is_uint && end.is_uint && start.uint_val <= end.uint_val &&
        end.uint_val < u64(len(offsets)) &&
        state[offsets[int(start.uint_val)]:offsets[int(end.uint_val)]] == value.text
}

@(private)
encode_extraction :: proc(out: ^Decision_Writer, state: string, offsets: []int, kind: string, answer: wire.Json) -> bool {
 value, has_value := wire.json_get(answer, "value")
 put_decision(out, "{\"type\":")
 quote_decision(out, kind)
 if kind == "text" {
  span := member(answer, "span")
  if !has_value || !valid_span(state, offsets, value, span) { return false }
  put_decision(out, ",\"span\":")
  encode_decision_json(out, span)
 } else {
  values, has_values := wire.json_get(answer, "values")
  if has_value == has_values { return false }
  if has_values { value = values }
  spans := member(answer, "spans")
  if value.kind != .Array || spans.kind != .Array || len(value.items) != len(spans.items) { return false }
  for item, i in value.items {
   span := spans.items[i]
   if item.kind != .String || strings.contains(item.text, LOOPBACK_TOKEN) ||
      (span.kind != .Null && !valid_span(state, offsets, item, span)) { return false }
  }
  put_decision(out, ",\"spans\":")
  encode_decision_json(out, spans)
 }
 put_decision(out, ",\"value\":")
 encode_decision_json(out, value)
 put_decision(out, "}")
 return !out.failed
}
