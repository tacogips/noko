#+test
package runstore

import "core:testing"
import rs "../runstate"
import fc "../flowcore"

@(test)
replay_rejects_rehashed_invalid_record :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 testing.expect(t, rs.create(a, plan, h))
 decision := rs.prepare(a, plan, h.identity, 1, {}, {event = {op = .Reserve}}, b)
 testing.expect_value(t, decision.status, rs.Status.Prepared)
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 body := write_record_body(decision.record)
 frame, digest, _ := encode_frame_envelope(body[:], prior)
 seal, _ := encode_seal(2, digest)
 image: [HEADER_BYTES+FRAME_BYTES+SEAL_BYTES]u8
 copy(image[:HEADER_BYTES], header[:]); copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:]); copy(image[HEADER_BYTES+FRAME_BYTES:], seal[:])
 head, summary, reason := replay_image(image[:], h, plan, 0, {}, nil, nil, a, b)
 testing.expect(t, reason == .None && head == b && head.revision == 2 && summary.revision == 2)
 testing.expect(t, a.revision == 0 && a.header.identity.run_id == 0 && a.active_n == 0)
 decision.record.now_ms = 1000
 body = write_record_body(decision.record)
 frame, digest, _ = encode_frame_envelope(body[:], prior)
 seal, _ = encode_seal(2, digest)
 copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:]); copy(image[HEADER_BYTES+FRAME_BYTES:], seal[:])
 head, _, reason = replay_image(image[:], h, plan, 0, {}, nil, nil, a, b)
 testing.expect(t, reason == .Corrupt && head == nil && a.revision == 0 && b.revision == 0)
}

// A rejected binding or damaged image must not expose prior workspace state.
@(test)
replay_rejects_binding_and_corruption_without_publishing :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 header, ok := encode_header(h)
 testing.expect(t, ok)
 digest: Digest
 copy(digest[:], header[112:])
 seal, ok2 := encode_seal(1, digest)
 testing.expect(t, ok2)
 image: [HEADER_BYTES+SEAL_BYTES]u8
 copy(image[:HEADER_BYTES], header[:])
 copy(image[HEADER_BYTES:], seal[:])
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 for mode in 0..<3 {
  testing.expect(t, rs.create(a, plan, h))
  testing.expect(t, rs.create(b, plan, h))
  expected := h
  if mode == 0 {expected.identity.run_id = 8}
  if mode == 1 {image[0] = 0}
  checkpoint := digest
  if mode == 2 {
   checkpoint[0] = 0
   if digest[0] == 0 {checkpoint[0] = 1}
  }
  rev: u64
  if mode == 2 {rev = 1}
  head, summary, reason := replay_image(image[:], expected, plan, rev, checkpoint, nil, nil, a, b)
  want := Reason.Corrupt
  if mode == 0 {want = .Identity_Mismatch}
  testing.expect_value(t, reason, want)
  testing.expect(t, head == nil && summary.revision == 0)
  testing.expect(t, a.revision == 0 && b.revision == 0 && a.header.identity.run_id == 0 && b.header.identity.run_id == 0)
  if mode == 1 {image[0] = header[0]}
 }
 head, summary, reason := replay_image(image[:], h, plan, 1, digest, nil, nil, a, b)
 testing.expect(t, reason == .None && head == a && summary.revision == 1)
}

// A failure after a valid prefix must not publish either workspace.
@(test)
replay_rejects_invalid_second_transition_without_partial_head :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 testing.expect(t, rs.create(a, plan, h))
 first := rs.prepare(a, plan, h.identity, 1, {}, {event = {op = .Reserve}}, b)
 testing.expect_value(t, first.status, rs.Status.Prepared)
 second := rs.prepare(b, plan, h.identity, 2, {}, {event = {op = .Dispatch, key = b.active[0].key}}, a)
 testing.expect_value(t, second.status, rs.Status.Prepared)
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 body1 := write_record_body(first.record)
 frame1, digest1, _ := encode_frame_envelope(body1[:], prior)
 body2 := write_record_body(second.record)
 frame2, digest2, _ := encode_frame_envelope(body2[:], digest1)
 seal, _ := encode_seal(3, digest2)
 image: [HEADER_BYTES+2*FRAME_BYTES+SEAL_BYTES]u8
 copy(image[:HEADER_BYTES], header[:])
 copy(image[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame1[:])
 copy(image[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame2[:])
 copy(image[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 head, info, reason := replay_image(image[:], h, plan, 0, {}, nil, nil, a, b)
 testing.expect(t, reason == .None && head == a && head.revision == 3 && info.revision == 3)
 testing.expect(t, b.revision == 0 && b.header.identity.run_id == 0 && b.active_n == 0)
 second.record.now_ms = 1000
 body2 = write_record_body(second.record)
 frame2, digest2, _ = encode_frame_envelope(body2[:], digest1)
 seal, _ = encode_seal(3, digest2)
 copy(image[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame2[:])
 copy(image[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 head, info, reason = replay_image(image[:], h, plan, 0, {}, nil, nil, a, b)
 testing.expect(t, reason == .Corrupt && head == nil && info.revision == 0 && a.revision == 0 && b.revision == 0)
 testing.expect(t, a.header.identity.run_id == 0 && b.header.identity.run_id == 0 && a.active_n == 0 && b.active_n == 0)
}

Replay_Result_Fixture :: struct { mode: int, calls: int }

replay_result_fixture :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, Reason) {
 f := cast(^Replay_Result_Fixture)ctx
 f.calls += 1
 switch f.mode {
 case 1: return 0, .Missing_Result
 case 2: return -1, .None
 case 3: return len(dst)+1, .None
 case 4: copy(dst, transmute([]u8)string("bad")); return 3, .None
 case 5: dst[0] = 0xff; dst[1] = 'e'; dst[2] = 's'; return 3, .None
 case: copy(dst, transmute([]u8)string("yes")); return 3, .None
 }
}

@(test)
replay_agent_result_failures_do_not_publish :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"child","kind":"agent"},{"id":"join","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"child"},{"id":"end","nodeId":"join"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left"],"concurrency":1}}}]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 8, deadline_ms = 100}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 if !rs.create(a, plan, h) {testing.expect(t, false); return}
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 image: [HEADER_BYTES+6*FRAME_BYTES+SEAL_BYTES]u8
 copy(image[:HEADER_BYTES], header[:])
 current, scratch := a, b
 for i in 0..<6 {
  cmd := rs.Command{event = {op = .Reserve}}
  if i % 3 != 0 {
   cmd.key = current.active[0].key
   if i % 3 == 1 {cmd.op = .Dispatch} else {
    cmd.op, cmd.outcome = .Complete, .Success
    if i == 5 {cmd.payload = transmute([]u8)string("yes")}
   }
  }
  d := rs.prepare(current, plan, h.identity, current.revision, {}, cmd, scratch)
  testing.expect_value(t, d.status, rs.Status.Prepared)
  if d.status != .Prepared {return}
  body := write_record_body(d.record)
  frame, digest, ok := encode_frame_envelope(body[:], prior)
  testing.expect(t, ok)
  copy(image[HEADER_BYTES+i*FRAME_BYTES:], frame[:])
  prior = digest
  current, scratch = scratch, current
 }
 seal, _ := encode_seal(7, prior)
 copy(image[HEADER_BYTES+6*FRAME_BYTES:], seal[:])
 for mode in 0..=5 {
  fixture := Replay_Result_Fixture{mode = mode}
  head, _, reason := replay_image(image[:], h, plan, 0, {}, replay_result_fixture, &fixture, a, b)
  testing.expect_value(t, fixture.calls, 1)
  if mode == 0 {testing.expect(t, reason == .None && head != nil && head.revision == 7)} else {
   expected := Reason.Bad_Result
   if mode == 1 {expected = .Missing_Result}
   testing.expect_value(t, reason, expected)
   testing.expect(t, head == nil && a.revision == 0 && b.revision == 0)
  }
 }
 head, _, reason := replay_image(image[:], h, plan, 0, {}, nil, nil, a, b)
 testing.expect(t, head == nil && reason == .Missing_Result && a.revision == 0 && b.revision == 0)
}
