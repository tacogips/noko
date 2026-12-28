package httpturns

import "core:math"
import "core:mem"
import "core:unicode/utf8"
import policy "../agentpolicy"
import wire "../../vendor/miko/wire"

@(private)
unit_number :: proc(v: wire.Json) -> bool {
 x, ok := wire.json_float(v)
 return ok && x >= 0 && x <= 1
}

@(private)
score_index :: proc(key: string, count: int) -> (int, bool) {
 if len(key) == 0 || len(key) > 3 || (len(key) > 1 && key[0] == '0') { return 0, false }
 index := 0
 for i in 0 ..< len(key) {
  if key[i] < '0' || key[i] > '9' { return 0, false }
  index = index * 10 + int(key[i] - '0')
 }
 return index, index < count
}

@(private)
valid_distribution :: proc(values, criteria: wire.Json) -> bool {
 if values.kind != .Object || len(values.items) != len(criteria.items) { return false }
 sum := 0.0
 for key, i in values.keys {
  if criteria.kind == .Array {
   if _, ok := score_index(key, len(criteria.items)); !ok { return false }
  } else if _, exists := wire.json_get(criteria, key); !exists { return false }
  n, ok := wire.json_float(values.items[i])
  if !ok || n < 0 || n > 1 { return false }
  sum += n
 }
 return math.abs(sum - 1) <= f64(len(values.items)) * 0.005 + 0.000001
}

@(private)
valid_legend :: proc(legend, criteria: wire.Json) -> bool {
 if legend.kind != .Object || len(legend.items) != len(criteria.items) { return false }
 for key, i in legend.keys {
  index, ok := score_index(key, len(criteria.items))
  item := legend.items[i]
  if !ok || item.kind != .String || item.text != criteria.items[index].text { return false }
 }
 return true
}

@(private)
encode_answer :: proc(out: ^Decision_Writer, kind: string, question, answer: wire.Json, native: bool) -> bool {
 criteria := member(question, "criteria")
 conf, has_conf := wire.json_get(answer, "confidence")
 prob, has_prob := wire.json_get(answer, "probabilities")
 legend, has_legend := wire.json_get(answer, "legend")
 if has_conf && !unit_number(conf) { return false }
 if has_prob && (kind != "choice" && kind != "score" || !valid_distribution(prob, criteria)) { return false }
 if has_legend && (kind != "score" || !valid_legend(legend, criteria)) { return false }
 if native {
  if (kind == "choice" || kind == "score") && (!has_prob || !has_conf) { return false }
  if kind == "score" && !has_legend || kind == "box" && !has_conf { return false }
 }
 value := member(answer, kind)
 switch kind {
 case "noul":
  if !unit_number(value) { return false }
 case "choice":
  if value.kind != .String { return false }
  if _, ok := wire.json_get(criteria, value.text); !ok { return false }
 case "score":
  x, ok := wire.json_float(value)
  if !ok || x < 0 || x > f64(len(criteria.items)-1) { return false }
 case "box":
  if !members_allowed(value, {"top", "bottom", "left", "right"}) || len(value.keys) != 4 { return false }
  sides: [4]f64
  for side, i in ([4]string{"top", "bottom", "left", "right"}) {
   x, ok := wire.json_float(member(value, side))
   if !ok || x < 0 || x > 1 { return false }
   sides[i] = x
  }
  if sides[0] >= sides[1] || sides[2] >= sides[3] { return false }
 case: return false
 }

 put_decision(out, "{\"type\":")
 quote_decision(out, kind)
 put_decision(out, ",")
 decision_key_out(out, kind)
 encode_typed_value(out, value)
 for option in ([3]string{"confidence", "legend", "probabilities"}) {
  if item, found := wire.json_get(answer, option); found {
   put_decision(out, ",")
   decision_key_out(out, option)
   encode_typed_value(out, item)
  }
 }
 put_decision(out, "}")
 return !out.failed
}

@(private)
encode_typed_value :: proc(out: ^Decision_Writer, v: wire.Json) {
 #partial switch v.kind {
 case .Number:
  number, ok := wire.json_float(v)
  if !ok { out.failed = true; return }
  decision_float(out, number)
 case .Object:
  put_decision(out, "{")
  previous := -1
  for _ in v.keys {
   i := next_decision_key(v.keys, previous)
   if previous >= 0 { put_decision(out, ",") }
   decision_key_out(out, v.keys[i])
   encode_typed_value(out, v.items[i])
   previous = i
  }
  put_decision(out, "}")
 case:
  encode_decision_json(out, v)
 }
}

@(private)
decode_decision :: proc(
 data: []u8, schema: Decision_Schema, d: policy.Decision_Destination,
 out: ^Decision_Writer, a: mem.Allocator,
) -> (usage: policy.Decision_Usage, refusal: string, verdict: policy.Verdict) {
 if !utf8.valid_string(string(data)) { return {}, "", .Invalid_Result }
 root, err := wire.json_parse(string(data), a)
 if err == .Memory { return {}, "", .Out_Of_Memory }
 if err != .None { return {}, "", .Invalid_Result }
 model, answers := member(root, "model"), member(root, "answers")
 if model.kind != .String || model.text != d.model || answers.kind != .Object ||
    len(answers.items) != len(schema.entries.items) { return {}, "", .Invalid_Result }
 checked_usage, usage_ok := decision_usage(root, d.engine == .OpenRouter)
 if !usage_ok { return {}, "", .Invalid_Usage }
 extraction := d.operation == .Extractions
 offsets: []int
 if extraction {
  ok: bool
  offsets, ok = scalar_offsets(schema.state, a)
  if !ok { return {}, "", .Out_Of_Memory }
 }
 put_decision(out, "{\"answers\":{")
 previous := -1
 refused := ""
 written := false
 for _ in schema.entries.keys {
  i := next_decision_key(schema.entries.keys, previous)
  previous = i
  key, question := schema.entries.keys[i], schema.entries.items[i]
  answer, found := wire.json_get(answers, key)
  tag := member(answer, "type")
  if !found || tag.kind != .String { return {}, "", .Invalid_Result }
  if tag.text == "refusal" {
   if refused == "" { refused = key }
   continue
  }
  if tag.text != member(question, "type").text { return {}, "", .Invalid_Result }
  if written { put_decision(out, ",") }
  written = true
  decision_key_out(out, key)
  if extraction {
   if !encode_extraction(out, schema.state, offsets, tag.text, answer) { return {}, "", .Invalid_Result }
  } else if !encode_answer(out, tag.text, question, answer, d.engine == .TypeSafe) {
   return {}, "", .Invalid_Result
  }
 }
 if refused != "" { return {}, refused, .Refused }
 put_decision(out, "},\"model\":")
 quote_decision(out, model.text)
 if checked_usage.present { usage_out(out, checked_usage) }
 put_decision(out, "}\n")
 if out.failed { return {}, "", .Invalid_Result }
 return checked_usage, "", .None
}
