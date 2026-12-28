package httpturns

import "core:mem"
import "core:strings"
import policy "../agentpolicy"
import httpturn "../../vendor/miko/httpturn"

// Request fields use the scratch arena and borrow keys and state from schema.
@(private)
miko_extraction_request :: proc(schema: Decision_Schema, d: policy.Decision_Destination, a: mem.Allocator) -> (httpturn.Extraction_Request, bool) {
 fields, err := make([]httpturn.Extraction_Field, len(schema.entries.items), a)
 if err != nil { return {}, false }
 for entry, i in schema.entries.items {
  instructions, ok := decision_fragment(member(entry, "instructions"), a)
  if !ok { return {}, false }
  field := httpturn.Extraction_Field{key = schema.entries.keys[i], instructions = instructions}
  if member(entry, "type").text == "list" { field.kind, field.items = .List, .Text }
  fields[i] = field
 }
 return {model = d.model, state = schema.state, family = httpturn.Model_Family(d.family), fields = fields}, true
}

@(private)
extraction_span_out :: proc(out: ^Decision_Writer, span: httpturn.Extraction_Span) {
 put_decision(out, "[")
 decision_uint(out, span.start)
 put_decision(out, ",")
 decision_uint(out, span.end)
 put_decision(out, "]")
}

@(private)
project_extraction :: proc(result: httpturn.Extraction_Result, request: httpturn.Extraction_Request,
                           out: ^Decision_Writer) -> Decision_Projection {
 if result.model != request.model || len(result.answers) != len(request.fields) {
  return {failure = .Invalid_Result}
 }
 u := result.usage
 if u.input_tokens > max(u64) - u.output_tokens { return {failure = .Invalid_Usage} }
 usage := policy.Decision_Usage{
  present = true, input_tokens = u.input_tokens, output_tokens = u.output_tokens,
  cost = u.cost, has_cost = u.has_cost, has_is_byok = u.is_byok != .Unset, is_byok = u.is_byok == .True,
 }
 refusal := ""
 keys: [128]string
 for answer, i in result.answers {
  field := request.fields[i]
  if answer.key != field.key || strings.contains(answer.key, LOOPBACK_TOKEN) {
   return {failure = .Invalid_Result}
  }
  keys[i] = field.key
  switch answer.kind {
  case .Refusal:
   if refusal == "" || field.key < refusal { refusal = field.key }
  case .Text:
   if field.kind != .Text || !answer.has_value || !answer.has_span || strings.contains(answer.value, LOOPBACK_TOKEN) {
    return {failure = .Invalid_Result}
   }
  case .List:
   if field.kind != .List || !answer.has_value { return {failure = .Invalid_Result} }
   for item in answer.items {
    if strings.contains(item.value, LOOPBACK_TOKEN) { return {failure = .Invalid_Result} }
   }
  }
 }
 if refusal != "" { return {failure = .Refused, refusal = refusal} }
 put_decision(out, "{\"answers\":{")
 previous := -1
 for _ in result.answers {
  i := next_decision_key(keys[:len(result.answers)], previous)
  if previous >= 0 { put_decision(out, ",") }
  previous = i
  answer := result.answers[i]
  decision_key_out(out, answer.key)
  if answer.kind == .Text {
   put_decision(out, "{\"type\":\"text\",\"span\":")
   extraction_span_out(out, answer.span)
   put_decision(out, ",\"value\":")
   quote_decision(out, answer.value)
  } else {
   put_decision(out, "{\"type\":\"list\",\"spans\":[")
   for item, j in answer.items {
    if j != 0 { put_decision(out, ",") }
    if item.has_span { extraction_span_out(out, item.span) }
    else { put_decision(out, "null") }
   }
   put_decision(out, "],\"value\":[")
   for item, j in answer.items {
    if j != 0 { put_decision(out, ",") }
    quote_decision(out, item.value)
   }
   put_decision(out, "]")
  }
  put_decision(out, "}")
 }
 decision_line_end(out, result.model, usage)
 return {usage = usage}
}
