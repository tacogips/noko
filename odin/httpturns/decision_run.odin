package httpturns

import "core:mem"
import "core:strings"
import "core:time"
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

// Fragments and questions use the caller's scratch arena and borrow sealed keys.
@(private)
miko_questions :: proc(schema: Decision_Schema, a: mem.Allocator) -> (string, []httpturn.Question, bool) {
 questions, err := make([]httpturn.Question, len(schema.entries.items), a)
 if err != nil { return "", nil, false }
 state, state_ok := decision_fragment(member(schema.root, "state"), a)
 if !state_ok { return "", nil, false }
 for entry, i in schema.entries.items {
  q := &questions[i]
  q.key = schema.entries.keys[i]
  instructions, ok := decision_fragment(member(entry, "instructions"), a)
  if !ok { return "", nil, false }
  q.instructions = instructions
  criteria := member(entry, "criteria")
  switch member(entry, "type").text {
  case "noul":
   q.kind = .Noul
   yes, ok1 := decision_fragment(member(criteria, "true"), a)
   no, ok2 := decision_fragment(member(criteria, "false"), a)
   if !ok1 || !ok2 { return "", nil, false }
   q.yes, q.no = yes, no
  case "choice":
   q.kind = .Choice
   choices, alloc_err := make([]httpturn.Criterion, len(criteria.items), a)
   if alloc_err != nil { return "", nil, false }
   for value, j in criteria.items {
    fragment, encoded := decision_fragment(value, a)
    if !encoded { return "", nil, false }
    choices[j] = {criteria.keys[j], fragment}
   }
   q.choices = choices
  case "score":
   q.kind = .Score
   scores, alloc_err := make([]string, len(criteria.items), a)
   if alloc_err != nil { return "", nil, false }
   for value, j in criteria.items {
    fragment, encoded := decision_fragment(value, a)
    if !encoded { return "", nil, false }
    scores[j] = fragment
   }
   q.scores = scores
  case "box":
   q.kind = .Box
  }
 }
 return state, questions, true
}

@(private)
execute_miko_decision :: proc(x: ^Decision_Exchange, req: httpturn.Decisions_Request, a: mem.Allocator) -> (Decision_Error, bool) {
 b := x.route.request.binding
 opts := httpturn.Options{
  vendor = .OpenRouter, operation = .Decisions,
  grant = {vendor = .OpenRouter, provider = "openrouter", base = b.destination.base,
           class = decision_class(x.ex), ctx = x.ex, revoked = revoked_proc},
  transport = {ctx = x.ex, send = send_miko_decision},
  clock = {ctx = x.controls.clock.ctx, now_ms = x.controls.clock.now_ms},
  deadline_ms = b.expiry_ms,
  limits = {request_bytes = DECISION_INPUT_CAP, response_bytes = x.ex.response_cap, events = u64(x.route.limits.events)},
 }
 cancel := agent.Cancel{ctx = x.controls.cancel.ctx, requested = x.controls.cancel.requested}
 if x.ex.mode == .Public {
  opts.grant.ctx, opts.grant.revoked = x, typed_revoked
  opts.clock = {ctx = x, now_ms = typed_clock}
  cancel = {ctx = x, requested = typed_cancelled}
 }
 result, err := httpturn.decide(&opts, req, cancel, a)
 defer httpturn.free_decision(&result, a)
 #partial switch err.kind {
 case .None, .Refused:
  if result.model != req.model || len(result.answers) != len(req.questions) { return .Protocol, false }
  return (.Refused if err.kind == .Refused else .None), !err.unknown_outcome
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
 return decision_run_checked(grant, run, route, data, {}, a)
}

// The reader context must be the identity sealed by the public issuer.
decision_run_public :: proc(
 grant: ^policy.Decision_Grant, run: ^policy.Decision_Run, route: policy.Decision_Route,
 data: []u8, authority: policy.Public_Decision_Authority, reader: Decision_Credential_Reader,
 a: mem.Allocator,
) -> (Decision_Result, Decision_Report) {
 b := route.request.binding
 if grant == nil || run == nil || reader.ctx == nil || reader.ctx != authority.reader_identity ||
    reader.read == nil || !decision_public_target_valid(b.destination) {
  return {}, {error = .Denied}
 }
 checked, reason := policy.resolve_public_decision(route.request, route.policy, route.launcher, route.workspace, route.limits, authority)
 if reason != .None || checked != route { return {}, {error = .Denied} }
 if !public_decision_installed() { return {}, {error = .Protocol} }
 return decision_run_checked(grant, run, route, data, reader, a)
}

@(private)
decision_run_checked :: proc(
 grant: ^policy.Decision_Grant, run: ^policy.Decision_Run, route: policy.Decision_Route,
 data: []u8, reader: Decision_Credential_Reader, a: mem.Allocator,
) -> (Decision_Result, Decision_Report) {
 b := route.request.binding
 public := b.destination.mode == .Public
 controls := b.source^
 if controls.clock.now_ms == nil || controls.cancel.requested == nil ||
    (controls.cleanup != nil && controls.revoke.requested == nil) {
  return {}, {error = .Denied}
 }
 arena: wire.Wipe_Arena
 wire.wipe_arena_init(&arena, a)
 defer wire.wipe_arena_destroy(&arena)
 scratch := wire.wipe_arena_allocator(&arena)
 schema: Decision_Schema
 if !public {
  error: Decision_Error
  schema, error = prepare_decision_schema(data, route, scratch)
  if error != .None { return {}, {error = error} }
 }
 if policy.decision_begin(grant, run, route) != .Ok { return {}, {error = .Denied} }
 ex := Exchange{mode = .Public if public else .Loopback, base = b.destination.base,
                authority = authority_of(b.destination.base),
                credential = "" if public else LOOPBACK_TOKEN, revoke = {ctx = controls.revoke.ctx, revoked = controls.revoke.requested},
                clock = adapter.Clock{ctx = controls.clock.ctx, now_ms = controls.clock.now_ms}, alloc = scratch,
                response_cap = route.limits.stream_bytes, control = {deadline_ms = b.expiry_ms}}
 x := Decision_Exchange{ex = &ex, run = run, grant = grant, route = route, controls = controls, fd = -1,
                        reader = reader}
 if !public { x.origin = b.destination.target[len("http://") + len(ex.authority):] }
 defer _ = mem.zero_explicit(raw_data(x.credential[:]), len(x.credential))
 ex.typed = &x
 building: Decision_Result
 report: Decision_Report
 facts: policy.Decision_Facts
 if public {
  stopped := stop_check(&ex)
  // The session represents the host expiry in signed nanoseconds.
  if !stopped && b.expiry_ms > u64(max(i64) / i64(time.Millisecond)) {
   stopped = policy.decision_stop(run, grant, b.ticket, .Timeout)
  }
  if stopped {
   report.error = .Stopped
  } else {
   schema, report.error = prepare_decision_schema(data, route, scratch)
   if report.error == .Memory { facts.failure = .Out_Of_Memory }
   if report.error != .None && facts.failure == .None { facts.failure = .Protocol }
  }
 }
 if !public || report.error == .None {
  building, report, facts = run_decision_exchange(&x, schema, scratch, a)
 }
 if public && stop_check(&ex) { facts.clean = false }
 // The original clock and signal bindings remain live across cleanup. Sample
 // revocation before destroying its descriptor, then commit with the clock.
 _ = policy.decision_sample(run, grant, b.ticket, now_ms(&ex), decision_external_stop(controls))
 if controls.cleanup != nil && !controls.cleanup(controls.cleanup_ctx) {
  facts.clean = false
  facts.failure = .Cleanup_Failed
  report.error = .Cleanup
 }
 if !public && run.phase == .Held {
  _ = policy.decision_stop(run, grant, b.ticket, .Protocol)
 }
 ex.done = true
 final_stop := policy.Stop_Cause.None
 if controls.cancel.requested(controls.cancel.ctx) { final_stop = .Cancelled }
 commit_time := now_ms(&ex)
 if public {
  if policy.decision_sample(run, grant, b.ticket, commit_time, final_stop) != .None { facts.clean = false }
  if run.phase == .Held { _ = policy.decision_stop(run, grant, b.ticket, .Protocol) }
 }
 finished := policy.decision_finish(run, grant, b.ticket, facts, commit_time, final_stop)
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
prepare_decision_schema :: proc(data: []u8, route: policy.Decision_Route, scratch: mem.Allocator) -> (Decision_Schema, Decision_Error) {
 if len(data) == 0 || len(data) > DECISION_INPUT_CAP || u64(len(data)) != route.request.size {
  return {}, .Invalid_Request
 }
 frozen, copy_err := make([]u8, len(data), scratch)
 if copy_err != nil { return {}, .Memory }
 copy(frozen, data)
 b := route.request.binding
 if decision_digest(frozen) != b.digest { return {}, .Denied }
 schema, parse_err := read_decision_schema(frozen, b.destination, scratch)
 if parse_err == .Memory { return {}, .Memory }
 if parse_err != .None { return {}, .Invalid_Request }
 return schema, .None
}

@(private)
run_decision_exchange :: proc(x: ^Decision_Exchange, schema: Decision_Schema, scratch, a: mem.Allocator) -> (Decision_Result, Decision_Report, policy.Decision_Facts) {
 facts := policy.Decision_Facts{failure = .Out_Of_Memory}
 report := Decision_Report{error = .Memory}
 b := x.route.request.binding
 legacy := b.destination.engine == .OpenRouter && b.destination.operation == .Decisions
 operation, _ := miko_typed_row(b.destination)
 if !legacy && operation == .None { return {}, {error = .Denied}, {failure = .Protocol} }
 if operation != .Extractions || x.ex.mode == .Public {
  response, err := make([]u8, int(x.ex.response_cap), scratch)
  if err != nil { return {}, report, facts }
  x.response = response
 }
 if http.decoder_init(&x.decoder, false, http.DEFAULT_META_CAP, scratch) != .None { return {}, report, facts }
 defer http.decoder_destroy(&x.decoder)
 output, output_err := make([]u8, int(x.route.limits.result_bytes), scratch)
 if output_err != nil { return {}, report, facts }
 writer := Decision_Writer{buf = output, public = true}
 decisions: httpturn.Decisions_Request
 extraction: httpturn.Extraction_Request
 system_one: httpturn.System_One_Request
 ok: bool
 if operation == .Extractions {
  extraction, ok = miko_extraction_request(schema, b.destination, scratch)
 } else {
  state: string
  questions: []httpturn.Question
  state, questions, ok = miko_questions(schema, scratch)
  if legacy {
   decisions = {model = b.destination.model, state = state, questions = questions, family = httpturn.Model_Family(b.destination.family)}
   if _, present := wire.json_get(schema.root, "provider"); present {
    decisions.provider = `{"allow_fallbacks":false}`
   }
  } else {
   system_one = {model = b.destination.model, state = state, questions = questions}
  }
 }
 if !ok { return {}, report, facts }
 if !policy.decision_dispatch(x.run, x.grant, b.ticket, now_ms(x.ex), decision_external_stop(x.controls)) {
  return {}, {error = .Stopped}, {}
 }
 projection: Decision_Projection
 known_outcome := false
 if legacy {
  report.error, known_outcome = execute_miko_decision(x, decisions, scratch)
  if known_outcome && physical_decision_clean(x) {
   projection.usage, projection.refusal, projection.failure = decode_decision(x.response[:x.used], schema, b.destination, &writer, scratch)
  }
 } else {
  unknown: bool
  report.error, projection, unknown = execute_miko_typed(x, schema, system_one, extraction, &writer, scratch)
  known_outcome = !unknown
 }
 // The synchronous Miko call has returned, even when validation prevented a POST.
 facts = {
  returned = true, complete = x.framed, clean = known_outcome && physical_decision_clean(x),
  status = x.ex.status, sends = u32(x.ex.counts.sends), possible_write = x.ex.possible_write,
 }
 if x.ex.latch == .Status { report.error = .Status }
 if x.memory_fault || x.ex.client_err == .Allocation { report.error = .Memory }
 if x.close_failed { report.error = .Cleanup }
 if x.credential_error != .Invalid { report.error = x.credential_error }
 if x.ex.mode == .Public && facts.clean && (report.error == .None || report.error == .Refused) {
  if failure := validate_public_decision_response(x, scratch); failure != .None {
   projection.failure = failure
  }
 }
 if projection.failure == .Refused && (report.error == .None || report.error == .Refused) {
  facts.failure = .Refused
  report.error = .Refused
  if x.ex.mode == .Loopback && !strings.contains(projection.refusal, LOOPBACK_TOKEN) {
   report.refusal_len = copy(report.refusal[:], projection.refusal)
  }
  return {}, report, facts
 }
 if report.error == .Memory || projection.failure == .Out_Of_Memory {
  facts.failure = .Out_Of_Memory
  return {}, {error = .Memory}, facts
 }
 if report.error == .Cleanup {
  facts.failure = .Cleanup_Failed
  return {}, report, facts
 }
 if report.error == .Invalid_Request {
  facts.failure = .Protocol
  return {}, report, facts
 }
 if projection.failure != .None {
  facts.failure = .Invalid_Result if legacy else projection.failure
  return {}, {error = .Protocol}, facts
 }
 if !facts.clean || report.error != .None {
  facts.failure = .Protocol
  if report.error == .None || report.error == .Refused { report.error = .Protocol }
  return {}, report, facts
 }
 line_text := string(output[:writer.used])
 if writer.failed || strings.contains(line_text, LOOPBACK_TOKEN) ||
    (x.ex.mode == .Public && strings.contains(line_text, string(x.credential[:x.credential_len]))) {
  facts.failure = .Invalid_Result
  return {}, {error = .Protocol}, facts
 }
 facts.answer_valid, facts.usage_valid, facts.usage = true, true, projection.usage
 line, alloc_err := make([]u8, writer.used, a)
 if alloc_err != nil {
  facts.failure = .Out_Of_Memory
  return {}, {error = .Memory}, facts
 }
 copy(line, output[:writer.used])
 return {line = line, allocator = a}, report, facts
}

@(private)
physical_decision_clean :: proc(x: ^Decision_Exchange) -> bool {
 return x.transport_eof && x.framed && x.closed && x.peer_eof && x.ex.latch == .None
}
