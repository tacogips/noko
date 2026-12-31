package httpturns

import "core:mem"
import "core:unicode/utf8"
import policy "../agentpolicy"
import agent "../../vendor/miko/agent"
import httpturn "../../vendor/miko/httpturn"
import wire "../../vendor/miko/wire"

@(private)
Decision_Projection :: struct {
 usage: policy.Decision_Usage,
 refusal: string, // borrows a sealed request key
 failure: policy.Verdict,
}

@(private)
typed_cancelled :: proc(ctx: rawptr) -> bool {
 x := (^Decision_Exchange)(ctx)
 return decision_transport_stop(x, now_ms(x.ex)) == .Cancelled
}

@(private)
typed_revoked :: proc(ctx: rawptr) -> bool {
 x := (^Decision_Exchange)(ctx)
 return decision_transport_stop(x, now_ms(x.ex)) != .None
}

@(private)
typed_clock :: proc(ctx: rawptr) -> u64 {
 x := (^Decision_Exchange)(ctx)
 now := now_ms(x.ex)
 _ = decision_transport_stop(x, now)
 return now
}

@(private)
miko_decision_error :: proc(err: httpturn.Decisions_Error) -> Decision_Error {
 #partial switch err.kind {
 case .None: return .None
 case .Refused: return .Refused
 case .InvalidRequest: return .Invalid_Request
 case .OutOfMemory: return .Memory
 case .Status: return .Status
 case: return .Protocol
 }
}

// Read only the host checks that the typed result cannot express.
@(private)
system_one_capture :: proc(x: ^Decision_Exchange, schema: Decision_Schema, a: mem.Allocator) -> (wire.Json, policy.Decision_Usage, policy.Verdict) {
 src := string(x.response[:x.used])
 if !utf8.valid_string(src) { return {}, {}, .Invalid_Result }
 root, err := wire.json_parse(src, a)
 if err == .Memory { return {}, {}, .Out_Of_Memory }
 if err != .None || root.kind != .Object { return {}, {}, .Invalid_Result }
 if _, found := wire.json_get(root, "error"); found { return {}, {}, .Invalid_Result }
 model, answers := member(root, "model"), member(root, "answers")
 if model.kind != .String || model.text != x.route.request.binding.destination.model ||
    answers.kind != .Object || len(answers.items) != len(schema.entries.items) {
  return {}, {}, .Invalid_Result
 }
 usage, ok := decision_usage(root, false)
 if !ok { return {}, {}, .Invalid_Usage }
 return answers, usage, .None
}

@(private)
system_one_fields_valid :: proc(answer: wire.Json, kind: string) -> bool {
 if conf, present := wire.json_get(answer, "confidence"); present && !unit_number(conf) { return false }
 if _, present := wire.json_get(answer, "probabilities"); present && kind != "choice" && kind != "score" { return false }
 if _, present := wire.json_get(answer, "legend"); present && kind != "score" { return false }
 return answer.kind == .Object
}

// The strict Miko decoder rejects refusals. Recover just the diagnostic on
// that failure, and only after validating all of the sibling answers.
@(private)
system_one_refusal :: proc(x: ^Decision_Exchange, schema: Decision_Schema, a: mem.Allocator) -> Decision_Projection {
 answers, _, failure := system_one_capture(x, schema, a)
 if failure != .None { return {failure = failure} }
 refusal := ""
 discard := Decision_Writer{public = true, discard = true}
 for key, i in schema.entries.keys {
  answer, found := wire.json_get(answers, key)
  tag := member(answer, "type")
  if !found || tag.kind != .String || !system_one_fields_valid(answer, tag.text) { return {failure = .Invalid_Result} }
  if tag.text == "refusal" {
   if refusal == "" || key < refusal { refusal = key }
   continue
  }
  question := schema.entries.items[i]
  decision_key_out(&discard, key)
  if tag.text != member(question, "type").text || !encode_answer(&discard, tag.text, question, answer, true) {
   return {failure = .Invalid_Result}
  }
 }
 if refusal == "" { return {failure = .Invalid_Result} }
 return {failure = .Refused, refusal = refusal}
}

@(private)
project_system_one :: proc(x: ^Decision_Exchange, schema: Decision_Schema, result: httpturn.System_One_Result,
                           out: ^Decision_Writer, a: mem.Allocator) -> Decision_Projection {
 d := x.route.request.binding.destination
 if result.model != d.model || len(result.answers) != len(schema.entries.items) { return {failure = .Invalid_Result} }
 answers, usage, failure := system_one_capture(x, schema, a)
 if failure != .None { return {failure = failure} }
 if usage.present != result.has_usage || usage.input_tokens != result.input_tokens || usage.output_tokens != result.output_tokens {
  return {failure = .Invalid_Usage}
 }
 put_decision(out, "{\"answers\":{")
 previous := -1
 for _ in result.answers {
  i := next_decision_key(schema.entries.keys, previous)
  if previous >= 0 { put_decision(out, ",") }
  previous = i
  answer := result.answers[i]
  key, question := schema.entries.keys[i], schema.entries.items[i]
  kind := member(question, "type").text
  raw, found := wire.json_get(answers, key)
  if !found || answer.key != key || !system_one_fields_valid(raw, kind) { return {failure = .Invalid_Result} }
  decision_key_out(out, key)
  put_decision(out, "{\"type\":")
  quote_decision(out, kind)
  put_decision(out, ",")
  decision_key_out(out, kind)
  switch answer.kind {
  case .Noul, .Score:
   if kind != ("noul" if answer.kind == .Noul else "score") { return {failure = .Invalid_Result} }
   decision_float(out, answer.value)
  case .Choice:
   if kind != "choice" { return {failure = .Invalid_Result} }
   quote_decision(out, answer.choice)
  case .Box, .Refusal: return {failure = .Invalid_Result}
  }
  if answer.has_confidence {
   put_decision(out, ",\"confidence\":")
   decision_float(out, answer.confidence)
  }
  if answer.has_legend {
   criteria := member(question, "criteria")
   put_decision(out, ",\"legend\":{")
   for entry, j in answer.legend {
    index, ok := score_index(entry.key, len(criteria.items))
    if !ok { return {failure = .Invalid_Result} }
    if j != 0 { put_decision(out, ",") }
    decision_key_out(out, entry.key)
    quote_decision(out, criteria.items[index].text)
   }
   put_decision(out, "}")
  }
  if answer.has_probabilities {
   keys: [128]string
   for probability, j in answer.probabilities { keys[j] = probability.key }
   put_decision(out, ",\"probabilities\":{")
   prior := -1
   for _ in answer.probabilities {
    j := next_decision_key(keys[:len(answer.probabilities)], prior)
    if prior >= 0 { put_decision(out, ",") }
    prior = j
    decision_key_out(out, keys[j])
    decision_float(out, answer.probabilities[j].value)
   }
   put_decision(out, "}")
  }
  put_decision(out, "}")
 }
 decision_line_end(out, result.model, usage)
 return {usage = usage}
}

@(private)
execute_miko_typed :: proc(x: ^Decision_Exchange, schema: Decision_Schema, system_one: httpturn.System_One_Request,
                           extraction: httpturn.Extraction_Request, out: ^Decision_Writer,
                           a: mem.Allocator) -> (Decision_Error, Decision_Projection, bool) {
 b := x.route.request.binding
 operation, provider := miko_typed_row(b.destination)
 // lifetime: the exchange and its source belong to the synchronous decision run.
 opts := httpturn.Typed_Options{
  grant = {operation = operation, provider = provider, base = b.destination.base,
           class = decision_class(x.ex), ctx = x, revoked = typed_revoked},
  transport = {ctx = x.ex, send = send_miko_typed},
  clock = {ctx = x, now_ms = typed_clock}, deadline_ms = b.expiry_ms,
  limits = {request_bytes = DECISION_INPUT_CAP, response_bytes = x.ex.response_cap, events = u64(x.route.limits.events)},
 }
 cancel := agent.Cancel{ctx = x, requested = typed_cancelled}
 if operation == .Extractions {
  result, err := httpturn.extract(&opts, extraction, cancel, a)
  defer httpturn.free_extraction(&result, a)
  if err.kind == .None || err.kind == .Refused {
   return miko_decision_error(err), project_extraction(result, extraction, out), err.unknown_outcome
  }
  return miko_decision_error(err), {}, err.unknown_outcome
 }
 if operation != .SystemOne { return .Denied, {}, false }
 result, err := httpturn.system_one(&opts, system_one, cancel, a)
 defer httpturn.free_system_one(&result, a)
 if err.kind == .None {
  return .None, project_system_one(x, schema, result, out, a), err.unknown_outcome
 }
 if err.kind == .Protocol && err.answer == .InvalidAnswer && physical_decision_clean(x) && x.ex.status == 200 {
  diagnostic := system_one_refusal(x, schema, a)
  if diagnostic.failure == .Refused { return .Refused, diagnostic, err.unknown_outcome }
  if diagnostic.failure == .Out_Of_Memory { return .Memory, diagnostic, err.unknown_outcome }
 }
 return miko_decision_error(err), {}, err.unknown_outcome
}
