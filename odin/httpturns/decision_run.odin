package httpturns

import "core:mem"
import "core:strings"
import "../adapter"
import policy "../agentpolicy"
import agent "../../vendor/miko/agent"
import httpturn "../../vendor/miko/httpturn"
import wire "../../vendor/miko/wire"
import http "../../vendor/odin-http-client/odin/http"

Decision_Error :: enum u8 { Invalid, None, Invalid_Request, Denied, Memory, Stopped, Protocol, Status, Refused, Cleanup }
Decision_Report :: struct {
 error: Decision_Error,
 stop: policy.Stop_Cause,
 receipt: policy.Decision_Receipt,
 refusal: [64]u8,
 refusal_len: int,
 counts: Counts,
}

@(private)
decision_fragment :: proc(v: wire.Json, a: mem.Allocator) -> (string, bool) {
 if v.kind == .Null { return "", true } // optional and already schema checked
 buf, err := make([]u8, 6 * len(v.text) + 2, a)
 if err != nil { return "", false }
 writer := Decision_Writer{buf = buf}
 quote_decision(&writer, v.text)
 return string(buf[:writer.used]), !writer.failed
}

@(private)
miko_decision_request :: proc(schema: Decision_Schema, d: policy.Decision_Destination, a: mem.Allocator) -> (httpturn.Decisions_Request, bool) {
 questions, err := make([]httpturn.Question, len(schema.entries.items), a)
 if err != nil { return {}, false }
 state, state_ok := decision_fragment(member(schema.root, "state"), a)
 if !state_ok { return {}, false }
 for entry, i in schema.entries.items {
  q := &questions[i]
  q.key = schema.entries.keys[i]
  instructions, ok := decision_fragment(member(entry, "instructions"), a)
  if !ok { return {}, false }
  q.instructions = instructions
  criteria := member(entry, "criteria")
  switch member(entry, "type").text {
  case "noul":
   q.kind = .Noul
   yes, ok1 := decision_fragment(member(criteria, "true"), a)
   no, ok2 := decision_fragment(member(criteria, "false"), a)
   if !ok1 || !ok2 { return {}, false }
   q.yes, q.no = yes, no
  case "choice":
   q.kind = .Choice
   choices, alloc_err := make([]httpturn.Criterion, len(criteria.items), a)
   if alloc_err != nil { return {}, false }
   for value, j in criteria.items {
    fragment, encoded := decision_fragment(value, a)
    if !encoded { return {}, false }
    choices[j] = {criteria.keys[j], fragment}
   }
   q.choices = choices
  case "score":
   q.kind = .Score
   scores, alloc_err := make([]string, len(criteria.items), a)
   if alloc_err != nil { return {}, false }
   for value, j in criteria.items {
    fragment, encoded := decision_fragment(value, a)
    if !encoded { return {}, false }
    scores[j] = fragment
   }
   q.scores = scores
  case "box":
   q.kind = .Box
  }
 }
 request := httpturn.Decisions_Request{model = d.model, state = state, questions = questions, family = httpturn.Model_Family(d.family)}
 if _, present := wire.json_get(schema.root, "provider"); present { request.provider = `{"allow_fallbacks":false}` }
 return request, true
}

@(private)
execute_miko_decision :: proc(x: ^Decision_Exchange, req: httpturn.Decisions_Request, a: mem.Allocator) -> (Decision_Error, bool) {
 b := x.route.request.binding
 opts := httpturn.Options{
  vendor = .OpenRouter, operation = .Decisions,
  grant = {vendor = .OpenRouter, provider = "openrouter", base = b.destination.base,
           class = httpturn.classify_base(b.destination.base), ctx = x.ex, revoked = revoked_proc},
  transport = {ctx = x.ex, send = send_miko_decision},
  clock = {ctx = x.controls.clock.ctx, now_ms = x.controls.clock.now_ms},
  deadline_ms = b.expiry_ms,
  limits = {request_bytes = DECISION_INPUT_CAP, response_bytes = x.ex.response_cap, events = u64(x.route.limits.events)},
 }
 result, err := httpturn.decide(&opts, req, agent.Cancel{ctx = x.controls.cancel.ctx, requested = x.controls.cancel.requested}, a)
 defer httpturn.free_decision(&result, a)
 #partial switch err.kind {
 case .None, .Refused:
  if result.model != req.model || len(result.answers) != len(req.questions) { return .Protocol, false }
  return (.Refused if err.kind == .Refused else .None), true
 case .InvalidRequest: return .Invalid_Request, false
 case .OutOfMemory: return .Memory, false
 case .Status: return .Status, false
 case: return .Protocol, false
 }
}

// The issuer supplies a previously issued grant at its original address.
// This synchronous call binds one fresh run to it, then spends it at handoff.
decision_run :: proc(
 grant: ^policy.Decision_Grant, run: ^policy.Decision_Run, route: policy.Decision_Route,
 data: []u8, a: mem.Allocator,
) -> (Decision_Result, Decision_Report) {
 b := route.request.binding
 checked, reason := policy.resolve_decision(route.request, route.policy, route.launcher, route.workspace, route.limits)
 if reason != .None || !decision_target_valid(b.destination) ||
    grant == nil || run == nil || checked != route {
  return {}, {error = .Denied}
 }
 controls := b.source^
 if controls.clock.now_ms == nil || controls.cancel.requested == nil ||
    (controls.cleanup != nil && controls.revoke.requested == nil) {
  return {}, {error = .Denied}
 }
 if len(data) == 0 || len(data) > DECISION_INPUT_CAP || u64(len(data)) != route.request.size {
  return {}, {error = .Invalid_Request}
 }
 arena: wire.Wipe_Arena
 wire.wipe_arena_init(&arena, a)
 defer wire.wipe_arena_destroy(&arena)
 scratch := wire.wipe_arena_allocator(&arena)
 frozen, copy_err := make([]u8, len(data), scratch)
 if copy_err != nil { return {}, {error = .Memory} }
 copy(frozen, data)
 if decision_digest(frozen) != b.digest { return {}, {error = .Denied} }
 schema, parse_err := read_decision_schema(frozen, b.destination, scratch)
 if parse_err == .Memory { return {}, {error = .Memory} }
 if parse_err != .None { return {}, {error = .Invalid_Request} }

 if policy.decision_begin(grant, run, route) != .Ok { return {}, {error = .Denied} }
 ex := Exchange{mode = .Loopback, base = b.destination.base, authority = authority_of(b.destination.base),
                credential = LOOPBACK_TOKEN, revoke = {ctx = controls.revoke.ctx, revoked = controls.revoke.requested},
                clock = adapter.Clock{ctx = controls.clock.ctx, now_ms = controls.clock.now_ms}, alloc = scratch,
                response_cap = route.limits.stream_bytes, control = {deadline_ms = b.expiry_ms}}
 x := Decision_Exchange{ex = &ex, run = run, grant = grant, route = route, controls = controls, fd = -1,
                        origin = b.destination.target[len("http://") + len(ex.authority):]}
 ex.typed = &x
 building, report, facts := run_decision_exchange(&x, schema, scratch, a)
 // The original clock and signal bindings remain live across cleanup. Sample
 // revocation before destroying its descriptor, then commit with the clock.
 _ = policy.decision_sample(run, grant, b.ticket, now_ms(&ex), decision_external_stop(controls))
 if controls.cleanup != nil && !controls.cleanup(controls.cleanup_ctx) {
  facts.clean = false
  facts.failure = .Cleanup_Failed
  report.error = .Cleanup
 }
 if run.phase == .Held {
  _ = policy.decision_stop(run, grant, b.ticket, .Protocol)
 }
 ex.done = true
 final_stop := policy.Stop_Cause.None
 if controls.cancel.requested(controls.cancel.ctx) { final_stop = .Cancelled }
 finished := policy.decision_finish(run, grant, b.ticket, facts, now_ms(&ex), final_stop)
 assert(finished)
 report.receipt = run.receipt
 report.counts = ex.counts
 if run.receipt.cause != .None && run.receipt.cause != .Protocol {
  report.error = .Stopped
  report.stop = run.receipt.cause
 }
 if run.receipt.verdict != .Ok {
  decision_result_destroy(&building)
  if report.error == .None { report.error = .Protocol }
  return {}, report
 }
 return building, report
}

@(private)
run_decision_exchange :: proc(x: ^Decision_Exchange, schema: Decision_Schema, scratch, a: mem.Allocator) -> (Decision_Result, Decision_Report, policy.Decision_Facts) {
 facts := policy.Decision_Facts{failure = .Out_Of_Memory}
 report := Decision_Report{error = .Memory}
 b := x.route.request.binding
 response, err := make([]u8, int(x.ex.response_cap), scratch)
 if err != nil { return {}, report, facts }
 x.response = response
 if http.decoder_init(&x.decoder, false, http.DEFAULT_META_CAP, scratch) != .None { return {}, report, facts }
 defer http.decoder_destroy(&x.decoder)
 output, output_err := make([]u8, int(x.route.limits.result_bytes), scratch)
 if output_err != nil { return {}, report, facts }
 writer := Decision_Writer{buf = output, public = true}
 miko := b.destination.engine == .OpenRouter && b.destination.operation == .Decisions
 miko_request: httpturn.Decisions_Request
 body: []u8
 if miko {
  ok: bool
  miko_request, ok = miko_decision_request(schema, b.destination, scratch)
  if !ok { return {}, report, facts }
 } else {
  buf, alloc_err := make([]u8, DECISION_INPUT_CAP, scratch)
  if alloc_err != nil { return {}, report, facts }
  request := Decision_Writer{buf = buf}
  encode_decision_json(&request, schema.root)
  if request.failed { return {}, {error = .Invalid_Request}, {failure = .Invalid_Result} }
  body = buf[:request.used]
 }
 if !policy.decision_dispatch(x.run, x.grant, b.ticket, now_ms(x.ex), decision_external_stop(x.controls)) {
  return {}, {error = .Stopped}, {}
 }
 clean := false
 report = {error = .None}
 if miko {
  report.error, clean = execute_miko_decision(x, miko_request, scratch)
 } else {
  sent := send_typed(x.ex, b.destination.target, httpturn.JSON_MEDIA_TYPE, body, {})
  clean = sent.end == .Eof
  if !clean { report.error = .Protocol }
 }
 facts = {
  returned = true, complete = x.framed, clean = clean && x.closed && x.peer_eof && x.ex.latch == .None,
  status = x.ex.status, sends = u32(x.ex.counts.sends), possible_write = x.ex.possible_write,
 }
 if x.ex.latch == .Status { report.error = .Status }
 if x.memory_fault || x.ex.client_err == .Allocation { report.error = .Memory }
 if x.close_failed { report.error = .Cleanup }
 if !facts.clean {
  facts.failure = .Protocol
  if report.error == .Memory { facts.failure = .Out_Of_Memory }
  if report.error == .Cleanup { facts.failure = .Cleanup_Failed }
  return {}, report, facts
 }
 usage, refusal, verdict := decode_decision(response[:x.used], schema, b.destination, &writer, scratch)
 facts.failure = verdict
 if verdict == .Refused {
  report.error = .Refused
  if !strings.contains(refusal, LOOPBACK_TOKEN) {
   report.refusal_len = copy(report.refusal[:], refusal)
  }
  return {}, report, facts
 }
 if verdict == .Out_Of_Memory { return {}, {error = .Memory}, facts }
 if verdict != .None || report.error != .None || strings.contains(string(output[:writer.used]), LOOPBACK_TOKEN) {
  facts.failure = .Invalid_Result
  return {}, {error = .Protocol}, facts
 }
 facts.answer_valid, facts.usage_valid, facts.usage = true, true, usage
 line, alloc_err := make([]u8, writer.used, a)
 if alloc_err != nil {
  facts.failure = .Out_Of_Memory
  return {}, {error = .Memory}, facts
 }
 copy(line, output[:writer.used])
 return {line = line, allocator = a}, report, facts
}
