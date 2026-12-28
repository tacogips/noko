#+test
package httpturns

import "core:fmt"
import "core:mem"
import "core:testing"
import "core:sys/posix"
import policy "../agentpolicy"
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
 offsets, ok := scalar_offsets(schema.state, a)
 if !testing.expect(t, ok && len(offsets) > 4) { return }
 testing.expect_value(t, schema.state[offsets[1]:offsets[3]], "東京")
 testing.expect_value(t, schema.state[offsets[3]:offsets[4]], "😀")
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
