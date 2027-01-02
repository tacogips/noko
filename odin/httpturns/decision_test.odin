#+test
package httpturns

import "core:fmt"
import "core:mem"
import "core:testing"
import "core:sys/posix"
import policy "../agentpolicy"
import httpturn "../../vendor/miko/httpturn"
import wire "../../vendor/miko/wire"

@(private)
Decision_Alloc_Failure :: struct {
 backing: mem.Allocator,
 seen, fail_at: int,
}

@(private)
fail_decision_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
                            old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
 f := (^Decision_Alloc_Failure)(data)
 if mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed {
  f.seen += 1
  if f.seen == f.fail_at { return nil, .Out_Of_Memory }
 }
 return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

@(private)
typed_test_now :: proc(_: rawptr) -> u64 { return 105 }
@(private)
typed_test_cancelled :: proc(_: rawptr) -> bool { return true }

@(test)
test_decision_allocation_failures_before_send :: proc(t: ^testing.T) {
 ticket := policy.Ticket{policy.Attempt{1, 9, 2, 3, 4, 5}, 6}
 control := policy.Control{ticket = ticket}
 source := policy.Decision_Source{clock = {now_ms = typed_test_now}, cancel = {requested = typed_test_cancelled}}
 model := fmt.tprintf("%d", ticket.serial)
 json := fmt.tprintf(`{{"model":"%s","state":"text","questions":{{"answer":{{"type":"noul","instructions":"yes?"}}}}}}`, model)
 body := transmute([]u8)json
 b := policy.Decision_Binding{
  destination = {.OpenRouter, .Decisions, .Loopback, .Other, "fixture", model,
                 "http://127.0.0.1:12/api", "http://127.0.0.1:12/api/alpha/decisions", 1},
  ticket = ticket, workspace_id = 7, start_ms = 100, expiry_ms = 110, control = &control,
  source = &source, digest = decision_digest(body),
 }
 limits := policy.Limits{10, 2048, 1024, 1}
 permission := policy.Decision_Permission{binding = b, exact_size = u64(len(body)), operations = {.Decision}, ceilings = limits}
 route := policy.Decision_Route{
  request = {b, u64(len(body))}, limits = limits,
  policy = {permit = permission, consent = true, revision = 1, launcher_id = 1, launcher_revision = 1, workspace_revision = 1},
  launcher = {permit = permission, id = 1, revision = 1, restricted = true},
  workspace = {permit = permission, id = 7, revision = 1, launcher_id = 1, isolated = true},
 }
 baseline := 0
 for step in 0 ..< 64 {
  injection := Decision_Alloc_Failure{context.allocator, 0, step}
  a := mem.Allocator{fail_decision_alloc, &injection}
  grant: policy.Decision_Grant
  run: policy.Decision_Run
  testing.expect_value(t, policy.decision_issue(&grant, route), policy.Grant_Result.Ok)
  result, report := decision_run(&grant, &run, route, body, a)
  testing.expect(t, result.line == nil && report.counts.sends == 0 && report.counts.dials == 0)
  decision_result_destroy(&result)
  if step == 0 {
   baseline = injection.seen
   testing.expect(t, baseline > 0 && baseline < 64)
   testing.expect_value(t, report.stop, policy.Stop_Cause.Cancelled)
  } else {
   testing.expect(t, report.error == .Memory || report.stop == .Cancelled)
  }
  if run.phase != .Idle {
   testing.expect_value(t, report.receipt.ticket, ticket)
   testing.expect_value(t, grant.state, policy.Grant_State.Spent)
  } else {
   testing.expect_value(t, grant.state, policy.Grant_State.Fresh)
  }
  if step >= baseline { break }
 }
}

@(test)
test_decision_schema_and_scalar_intervals :: proc(t: ^testing.T) {
 arena: wire.Wipe_Arena
 wire.wipe_arena_init(&arena, context.allocator)
 defer wire.wipe_arena_destroy(&arena)
 a := wire.wipe_arena_allocator(&arena)
 model := fmt.tprintf("%d", 7)
 d := policy.Decision_Destination{engine = .OpenRouter, operation = .Extractions, model = model}
 data := fmt.tprintf(`{{"model":"%s","state":"a東京😀!abcdef","fields":{{"x":{{"type":"text"}}}}}}`, model)
 schema, err := read_decision_schema(transmute([]u8)data, d, a)
 if !testing.expect_value(t, err, wire.Json_Fail.None) { return }
 fields := [?]httpturn.Extraction_Field{{key = "place"}, {key = "face"}}
 response := fmt.tprintf(`{{"model":"%s","answers":{{"place":{{"type":"text","value":"東京","span":[1,3]}},"face":{{"type":"text","value":"😀","span":[3,4]}}}},"usage":{{"input_tokens":1,"output_tokens":0}}}}`, model)
 opts := httpturn.Typed_Options{
  grant = {.Extractions, "openrouter", "http://127.0.0.1:12/api", .Loopback, nil, typed_test_live},
  transport = {&response, typed_interval_response},
  clock = {now_ms = typed_test_now}, deadline_ms = 110,
 }
 result, read_error := httpturn.extract(&opts, {model, schema.state, .Other, fields[:]}, {}, context.allocator)
 defer httpturn.free_extraction(&result, context.allocator)
 if !testing.expect_value(t, read_error.kind, httpturn.Decisions_Error_Kind.None) { return }
 if !testing.expect_value(t, len(result.answers), 2) { return }
 testing.expect_value(t, result.answers[0].span, httpturn.Extraction_Span{1, 3})
 testing.expect_value(t, result.answers[0].value, "東京")
 testing.expect_value(t, result.answers[1].span, httpturn.Extraction_Span{3, 4})
 testing.expect_value(t, result.answers[1].value, "😀")
 for invalid in ([4]string{
  `{{"model":"%s","state":"x","fields":{{"x":{{"type":"text","tools":[]}}}}}}`,
  `{{"model":"%s","state":"x","fields":{{"x":{{"type":"text"}},"x":{{"type":"text"}}}}}}`,
  `{{"model":"%s","state":"x","fields":{{"x":{{"type":"text"}}}}}}{{}}`,
  `{{"model":"%s","state":"x","fields":{{"x":{{"type":"list","items":"number"}}}}}}`,
 }) {
  input := fmt.tprintf(invalid, model)
  _, bad := read_decision_schema(transmute([]u8)input, d, a)
  testing.expect(t, bad != .None)
 }
}

@(test)
test_decision_close_fault_is_latched_once :: proc(t: ^testing.T) {
 exchange: Exchange
 typed := Decision_Exchange{ex = &exchange, fd = 123, framed = true, peer_eof = true}
 close_decision_fd(&typed, proc(fd: posix.FD) -> bool { return fd != 123 })
 testing.expect(t, typed.close_failed && !typed.closed && typed.fd == -1)
 testing.expect_value(t, exchange.latch, Latch.Other)
 close_decision_fd(&typed, proc(_: posix.FD) -> bool { panic("second close") })
 testing.expect(t, typed.close_failed && !typed.closed)
}

@(private)
typed_test_live :: proc(_: rawptr) -> bool { return false }

@(private)
typed_interval_response :: proc(ctx: rawptr, req: httpturn.Typed_Request, control: httpturn.Control,
                                 receiver: httpturn.Receiver) -> httpturn.Send_Result {
 response := (^string)(ctx)^
 if control.stop(control.ctx) != .None || req.operation != .Extractions ||
    !receiver.head(receiver.ctx, 200) || !receiver.bytes(receiver.ctx, transmute([]u8)response) {
  return {end = .Failure}
 }
 return {end = .Eof, possible_write = true}
}

@(test)
test_decision_typed_transport_rejects_corrupted_request :: proc(t: ^testing.T) {
 ticket := policy.Ticket{policy.Attempt{1, 9, 2, 3, 4, 5}, 6}
 control := policy.Control{ticket = ticket}
 source := policy.Decision_Source{clock = {now_ms = typed_test_now}, cancel = {requested = typed_test_live}}
 model := fmt.tprintf("%d", ticket.serial)
 for operation in ([2]httpturn.Typed_Operation{.SystemOne, .Extractions}) {
  engine := policy.Decision_Provider.TypeSafe if operation == .SystemOne else .OpenRouter
  route_kind := policy.Decision_Operation.Decisions if operation == .SystemOne else .Extractions
  path, suffix := policy.decision_paths(engine, route_kind)
  base := fmt.tprintf("http://127.0.0.1:12%s", path)
  target := fmt.tprintf("%s%s", base, suffix)
  b := policy.Decision_Binding{
   destination = {engine, route_kind, .Loopback, .Other, "fixture", model, base, target, 1},
   ticket = ticket, workspace_id = 7, start_ms = 100, expiry_ms = 110, control = &control, source = &source,
  }
  limits := policy.Limits{10, 2048, 1024, 1}
  permission := policy.Decision_Permission{binding = b, exact_size = 2, operations = {.Decision}, ceilings = limits}
  route := policy.Decision_Route{
   request = {b, 2}, limits = limits,
   policy = {permit = permission, consent = true, revision = 1, launcher_id = 1, launcher_revision = 1, workspace_revision = 1},
   launcher = {permit = permission, id = 1, revision = 1, restricted = true},
   workspace = {permit = permission, id = 7, revision = 1, launcher_id = 1, isolated = true},
  }
  for fault in 0 ..< 14 {
   grant: policy.Decision_Grant
   run: policy.Decision_Run
   if !testing.expect_value(t, policy.decision_issue(&grant, route), policy.Grant_Result.Ok) ||
      !testing.expect_value(t, policy.decision_begin(&grant, &run, route), policy.Grant_Result.Ok) ||
      !testing.expect(t, policy.decision_dispatch(&run, &grant, ticket, 105, .None)) { return }
   ex := Exchange{mode = .Loopback, base = base, authority = authority_of(base), clock = {now_ms = typed_test_now},
                  credential = LOOPBACK_TOKEN}
   x := Decision_Exchange{ex = &ex, run = &run, grant = &grant, route = route, controls = source, fd = -1}
   ex.typed = &x
   _, provider := miko_typed_row(b.destination)
   req := httpturn.Typed_Request{operation, provider, .Loopback, base, target, httpturn.JSON_MEDIA_TYPE, {123,125}, false}
   c := httpturn.Control{deadline_ms = 110, stop = proc(_: rawptr) -> httpturn.Stop { panic("invalid request polled transport") }}
   receiver := httpturn.Receiver{
    head = proc(_: rawptr, _: u16) -> bool { panic("unexpected head") },
    bytes = proc(_: rawptr, _: []u8) -> bool { panic("unexpected bytes") },
   }
   switch fault {
   case 0: req.operation = .Extractions if operation == .SystemOne else .SystemOne
   case 1: req.provider = "different"
   case 2: req.destination = .Public
   case 3: req.base = "http://127.0.0.1:13/api"
   case 4: req.target = base
   case 5: c.deadline_ms += 1
   case 6: c.stop = nil
   case 7: receiver.head = nil
   case 8: receiver.bytes = nil
   case 9: req.image_header = true
   case 10: req.media_type = "text/plain"
   case 11: req.body = nil
   case 12: grant.state = .Spent
   case 13: ex.mode = .Public
   }
   sent := send_miko_typed(&ex, req, c, receiver)
   testing.expect(t, sent.end == .Failure && !sent.possible_write && !run.sent)
   testing.expect_value(t, ex.counts, Counts{})
   testing.expect_value(t, ex.auth_buf, [AUTH_BUF]u8{})
   testing.expect_value(t, ex.raw_buf, [RAW_BUF]u8{})
  }
 }
}
