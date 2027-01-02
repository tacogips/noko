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

// A reader sees the reference's size, all zero, however large the result before.

@(private = "file")
Exposed_Fault :: enum {Healthy, Partial, Over_Report, Bad_Hash}

@(private = "file")
Exposed :: struct {
 fault: Exposed_Fault,
 at: int, // the call that fails
 long: int, // the size of the odd calls; the even ones hold two bytes
 calls, exposed: int,
 dirty: bool, // a nonzero byte or another size was shown
}

@(private = "file")
exposed_read :: proc(ctx: rawptr, key: rs.Key, ref: rs.Ref, dst: []u8) -> (int, Reason) {
 e := cast(^Exposed)ctx
 e.calls += 1
 e.exposed += len(dst)
 want := e.long if e.calls % 2 == 1 else 2
 if len(dst) != want || int(ref.size) != want {e.dirty = true}
 for b in dst {if b != 0 {e.dirty = true; break}}
 byte := u8('x') if len(dst) == e.long else u8('o')
 if e.calls == e.at && e.fault == .Partial {
  if len(dst) > 0 {dst[0] = byte}
  return 1, .IO
 }
 for &b in dst {b = byte}
 if e.calls == e.at {
  #partial switch e.fault {
  case .Over_Report: return len(dst)+1, .None
  case .Bad_Hash: dst[0] = 'z'
  }
 }
 return len(dst), .None
}

@(private = "file", thread_local) exposed_image: []u8

@(private = "file")
exposed_transfer :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if write || offset < 0 || offset > i64(len(exposed_image)) {return -1, false}
 return copy(data, exposed_image[offset:]), false
}

// A literal entry and four recorded steps: fifteen records, the results of the
// recorded steps alternating between `long` bytes and two. Agent replies are
// bounded by the text limit; a data step may store the full result limit and
// needs the version four header.
@(private = "file")
expose_replay :: proc(t: ^testing.T, data: bool) {
 AGENTS :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"one","nodeId":"ag"},{"id":"two","nodeId":"ag"},{"id":"three","nodeId":"ag"},{"id":"four","nodeId":"ag"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"one"}},{"fromStepId":"one","target":{"kind":"local","toStepId":"two"}},{"fromStepId":"two","target":{"kind":"local","toStepId":"three"}},{"fromStepId":"three","target":{"kind":"local","toStepId":"four"}}]}`
 PASSES :: `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"p","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"one","nodeId":"p"},{"id":"two","nodeId":"p"},{"id":"three","nodeId":"p"},{"id":"four","nodeId":"p"}],"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"one"}},{"fromStepId":"one","target":{"kind":"local","toStepId":"two"}},{"fromStepId":"two","target":{"kind":"local","toStepId":"three"}},{"fromStepId":"three","target":{"kind":"local","toStepId":"four"}}]}`
 json := string(PASSES) if data else string(AGENTS)
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 if !testing.expect(t, code == .None && plan != nil) {return}
 defer fc.plan_release(&plan)
 if data {
  // What flowplan/local does for a data step.
  for step in 1..<5 {plan.nodes[plan.steps[step].node].kind = .Data}
  plan.versioned = 4
 }
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 8, deadline_ms = 100, commands = data}
 RECORDS :: 15
 long_size := fc.MAX_RESULT_BYTES if data else fc.MAX_TEXT_BYTES
 a := new(rs.Workspace)
 if !testing.expect(t, a != nil) {return}
 defer free(a)
 b := new(rs.Workspace)
 if !testing.expect(t, b != nil) {return}
 defer free(b)
 long, long_error := make([]u8, long_size)
 if !testing.expect(t, long_error == nil) {return}
 defer delete(long)
 for &c in long {c = 'x'}
 image, image_error := make([]u8, HEADER_BYTES+RECORDS*FRAME_BYTES+SEAL_BYTES)
 if !testing.expect(t, image_error == nil) {return}
 defer delete(image)
 if !testing.expect(t, rs.create(a, plan, h)) {return}
 header, header_ok := encode_header(h)
 if !testing.expect(t, header_ok) {return}
 copy(image, header[:])
 prior: Digest
 copy(prior[:], header[112:])
 current, scratch := a, b
 for i in 0..<RECORDS {
  cmd := rs.Command{event = {op = .Reserve}}
  if i % 3 != 0 {
   cmd.key = current.active[0].key
   if i % 3 == 1 {cmd.op = .Dispatch} else {
    cmd.op, cmd.outcome = .Complete, .Success
    // The literal entry stores nothing.
    if i > 2 {cmd.payload = long if (i/3) % 2 == 1 else transmute([]u8)string("oo")}
   }
  }
  d := rs.prepare(current, plan, h.identity, current.revision, {}, cmd, scratch)
  if !testing.expectf(t, d.status == rs.Status.Prepared, "record %d: %v", i, d.status) {return}
  body := write_record_body(d.record)
  frame, digest, ok := encode_frame_envelope(body[:], prior)
  if !testing.expect(t, ok) {return}
  copy(image[HEADER_BYTES+i*FRAME_BYTES:], frame[:])
  prior = digest
  current, scratch = scratch, current
 }
 seal, seal_ok := encode_seal(RECORDS+1, prior)
 if !testing.expect(t, seal_ok) {return}
 copy(image[HEADER_BYTES+RECORDS*FRAME_BYTES:], seal[:])
 exposed_image = image
 // Runs before the image is freed.
 defer exposed_image = nil

 total := 2*long_size+4
 for stream in ([2]bool{false, true}) {
  for fault in Exposed_Fault {
   // The second read follows the longest result.
   e := Exposed{fault = fault, at = 2, long = long_size}
   replay_bytes_cleared, replay_bytes_final = 0, 0
   head: ^rs.Workspace
   reason: Reason
   if stream {
    head, _, reason = replay_stream(0, u64(len(image)), h, plan, 0, {}, exposed_transfer, exposed_read, &e, a, b)
   } else {
    head, _, reason = replay_image(image, h, plan, 0, {}, exposed_read, &e, a, b)
   }
   testing.expectf(t, !e.dirty, "data %v stream %v %v: stale or extra bytes", data, stream, fault)
   testing.expectf(t, replay_bytes_final == fc.MAX_RESULT_BYTES, "data %v stream %v %v: final wipe %d", data, stream, fault, replay_bytes_final)
   if fault == .Healthy {
    testing.expectf(t, reason == .None && head != nil && head.revision == RECORDS+1, "data %v stream %v: %v", data, stream, reason)
    testing.expect(t, e.calls == 4 && e.exposed == total && replay_bytes_cleared == total)
    continue
   }
   want := Reason.IO if fault == .Partial else Reason.Bad_Result
   testing.expectf(t, reason == want && head == nil && a.revision == 0 && b.revision == 0, "data %v stream %v %v: %v", data, stream, fault, reason)
   testing.expect(t, e.calls == 2 && e.exposed == long_size+2 && replay_bytes_cleared == long_size+2)
  }
 }
}

@(test)
replay_readers_see_only_the_referenced_size :: proc(t: ^testing.T) {
 expose_replay(t, false)
}

// The same at the full result limit, which only a wave-zero step of a recorded
// kind other than an agent or command reaches.
@(test)
replay_data_readers_see_only_the_referenced_size :: proc(t: ^testing.T) {
 expose_replay(t, true)
}
