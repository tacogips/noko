#+test
package runstore

import "core:testing"
import rs "../runstate"
import fc "../flowcore"

@(private, thread_local) stream_fixture: [HEADER_BYTES+SEAL_BYTES]u8
@(private, thread_local) stream_cut: int
@(private)
stream_read_fixture :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if write || offset < 0 || offset >= i64(stream_cut) {return 0, false}
 n := min(len(data), min(7, stream_cut-int(offset)))
 copy(data[:n], stream_fixture[int(offset):int(offset)+n])
 return n, false
}

@(private, thread_local) replay_seal_reads: int
@(private)
stream_changed_seal :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if write || offset < 0 || int(offset)+len(data) > len(stream_fixture) {return 0, false}
 copy(data, stream_fixture[int(offset):int(offset)+len(data)])
 if offset == HEADER_BYTES {
  replay_seal_reads += 1
  if replay_seal_reads == 2 {data[0] ~= 1}
 }
 return len(data), false
}

@(test)
stream_replay_rejects_seal_changed_after_validation :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 header, _ := encode_header(h)
 digest: Digest
 copy(digest[:], header[112:])
 seal, _ := encode_seal(1, digest)
 copy(stream_fixture[:HEADER_BYTES], header[:])
 copy(stream_fixture[HEADER_BYTES:], seal[:])
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 replay_seal_reads = 0
 head, summary, reason := replay_stream(0, u64(len(stream_fixture)), h, plan, 0, {}, stream_changed_seal, nil, nil, a, b)
 testing.expect_value(t, replay_seal_reads, 2)
 testing.expect(t, reason == .Corrupt && head == nil && summary.revision == 0)
 testing.expect(t, a.revision == 0 && b.revision == 0 && a.header.identity.run_id == 0 && b.header.identity.run_id == 0)
 stream_cut = len(stream_fixture)
 head, summary, reason = replay_stream(0, u64(len(stream_fixture)), h, plan, 0, {}, stream_read_fixture, nil, nil, a, b)
 testing.expect(t, reason == .None && head == a && summary.revision == 1)
}

@(private, thread_local) stream_chain: [HEADER_BYTES+2*FRAME_BYTES+SEAL_BYTES]u8
@(private, thread_local) stream_chain_cut: int
@(private)
stream_chain_cut_read :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if write || offset < 0 || offset >= i64(stream_chain_cut) {return 0, false}
 n := min(len(data), min(11, stream_chain_cut-int(offset)))
 copy(data[:n], stream_chain[int(offset):int(offset)+n])
 return n, false
}

// Neither a truncated frame nor a truncated seal may expose a partial head.
@(test)
stream_envelope_rejects_every_multiframe_cut :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 19, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 first := rs.Record{identity = h.identity, expected = 1, revision = 2}
 last := rs.Record{identity = h.identity, expected = 2, revision = 3, terminal = {identity = h.identity, revision = 3, cause = .Cancelled}}
 body_a, body_b := write_record_body(first), write_record_body(last)
 frame_a, digest_a, _ := encode_frame_envelope(body_a[:], prior)
 frame_b, digest_b, _ := encode_frame_envelope(body_b[:], digest_a)
 seal, _ := encode_seal(3, digest_b)
 copy(stream_chain[:HEADER_BYTES], header[:])
 copy(stream_chain[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame_a[:])
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame_b[:])
 copy(stream_chain[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 for cut in 0..<len(stream_chain) {
  stream_chain_cut = cut
  got, summary, ok := validate_stream_envelope(0, u64(cut), 0, {}, stream_chain_cut_read)
  if ok || got != (rs.Header{}) || summary != (Summary{}) {testing.expect(t, false); return}
  got, summary, ok = validate_stream_envelope(0, u64(len(stream_chain)), 0, {}, stream_chain_cut_read)
  if ok || got != (rs.Header{}) || summary != (Summary{}) {testing.expect(t, false); return}
 }
 stream_chain_cut = len(stream_chain)
 got, summary, ok := validate_stream_envelope(0, u64(len(stream_chain)), 3, digest_b, stream_chain_cut_read)
 testing.expect(t, ok && got == h && summary.revision == 3 && summary.digest == digest_b && summary.terminal == last.terminal)
}

@(private)
stream_chain_read :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if write || offset < 0 || offset >= i64(len(stream_chain)) {return 0, false}
 n := min(len(data), min(11, len(stream_chain)-int(offset)))
 copy(data[:n], stream_chain[int(offset):int(offset)+n])
 return n, false
}

@(test)
stream_prefixes_publish_only_after_complete_validation :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 21, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 header, _ := encode_header(h)
 initial: Digest
 copy(initial[:], header[112:])
 record := rs.Record{identity = h.identity, expected = 1, revision = 2}
 body := write_record_body(record)
 frame, next, _ := encode_frame_envelope(body[:], initial)
 seal, _ := encode_seal(2, next)
 copy(stream_chain[:HEADER_BYTES], header[:])
 copy(stream_chain[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:])
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+FRAME_BYTES+SEAL_BYTES], seal[:])
 size := u64(HEADER_BYTES+FRAME_BYTES+SEAL_BYTES)
 first, second := Digest{0 = 42}, Digest{0 = 43}
 stream_chain[HEADER_BYTES+20] ~= 1
 _, _, reason := validate_stream_prefixes_checked(0, size, 0, {}, 1, &first, 2, &second, stream_chain_read)
 testing.expect(t, reason == .Corrupt && first == (Digest{0 = 42}) && second == (Digest{0 = 43}))
 stream_chain[HEADER_BYTES+20] ~= 1
 _, _, reason = validate_stream_prefixes_checked(0, size, 0, {}, 1, &first, 2, &second, stream_chain_read)
 testing.expect(t, reason == .None && first == initial && second == next)
 // A structurally valid seal with a different digest fails only after both
 // requested prefixes have been computed. Neither output may be published.
 wrong := next
 wrong[0] ~= 1
 bad_seal, _ := encode_seal(2, wrong)
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+FRAME_BYTES+SEAL_BYTES], bad_seal[:])
 first, second = Digest{0 = 42}, Digest{0 = 43}
 got, summary, seal_reason := validate_stream_prefixes_checked(0, size, 0, {}, 1, &first, 2, &second, stream_chain_read)
 testing.expect(t, seal_reason == .Corrupt && got == (rs.Header{}) && summary == (Summary{}))
 testing.expect(t, first == (Digest{0 = 42}) && second == (Digest{0 = 43}))
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+FRAME_BYTES+SEAL_BYTES], seal[:])
 _, _, reason = validate_stream_prefixes_checked(0, size, 0, {}, 1, &first, 2, &second, stream_chain_read)
 testing.expect(t, reason == .None && first == initial && second == next)
}

@(test)
stream_envelope_checks_each_record_and_checkpoint :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
 h.identity.definition[0], h.identity.policy[0] = 1, 2
 header, _ := encode_header(h)
 first: Digest
 copy(first[:], header[112:])
 r2 := rs.Record{identity = h.identity, expected = 1, revision = 2}
 r3 := rs.Record{identity = h.identity, expected = 2, revision = 3}
 r3.terminal = {identity = h.identity, revision = 3, cause = .Cancelled}
 body2, body3 := write_record_body(r2), write_record_body(r3)
 frame2, second, _ := encode_frame_envelope(body2[:], first)
 frame3, third, _ := encode_frame_envelope(body3[:], second)
 seal, _ := encode_seal(3, third)
 copy(stream_chain[:HEADER_BYTES], header[:])
 copy(stream_chain[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame2[:])
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame3[:])
 copy(stream_chain[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 for revision in u64(1)..=3 {
  checkpoint := first
  if revision == 2 {checkpoint = second}
  if revision == 3 {checkpoint = third}
  _, summary, ok := validate_stream_envelope(0, u64(len(stream_chain)), revision, checkpoint, stream_chain_read)
  testing.expect(t, ok && summary.revision == 3 && summary.digest == third && summary.terminal == r3.terminal)
  checkpoint[0] ~= 1
  _, _, ok = validate_stream_envelope(0, u64(len(stream_chain)), revision, checkpoint, stream_chain_read)
  testing.expect(t, !ok)
 }
 // A validly rehashed discontinuity must fail independently of checksums.
 r2.expected = 0
 bad := write_record_body(r2)
 frame2, second, _ = encode_frame_envelope(bad[:], first)
 frame3, third, _ = encode_frame_envelope(body3[:], second)
 seal, _ = encode_seal(3, third)
 copy(stream_chain[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame2[:])
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame3[:])
 copy(stream_chain[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 _, _, ok := validate_stream_envelope(0, u64(len(stream_chain)), 0, {}, stream_chain_read)
 testing.expect(t, !ok)
}

@(test)
stream_envelope_short_reads_and_corruption :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 7}, limit = 1, deadline_ms = 10}
 h.identity.definition[0] = 1
 h.identity.policy[0] = 2
 bytes, ok := encode_header(h)
 testing.expect(t, ok)
 copy(stream_fixture[:HEADER_BYTES], bytes[:])
 digest: Digest
 copy(digest[:], bytes[112:144])
 seal, sealed := encode_seal(1, digest)
 testing.expect(t, sealed)
 copy(stream_fixture[HEADER_BYTES:], seal[:])
 stream_cut = len(stream_fixture)
 actual, summary, good := validate_stream_envelope(0, u64(len(stream_fixture)), 1, digest, stream_read_fixture)
 testing.expect(t, good && actual == h && summary.revision == 1 && summary.digest == digest)
 stream_cut -= 1
 _, _, good = validate_stream_envelope(0, u64(len(stream_fixture)), 0, {}, stream_read_fixture)
 testing.expect(t, !good)
 stream_cut += 1
 stream_fixture[HEADER_BYTES+20] ~= 1
 _, _, good = validate_stream_envelope(0, u64(len(stream_fixture)), 0, {}, stream_read_fixture)
 testing.expect(t, !good)
 stream_fixture[HEADER_BYTES+20] ~= 1
 digest[0] ~= 1
 _, _, good = validate_stream_envelope(0, u64(len(stream_fixture)), 1, digest, stream_read_fixture)
 testing.expect(t, !good)
}

// A truncated image must never expose a partial header or summary, whether
// the caller knows its true length or a read stops before the declared EOF.
@(test)
stream_envelope_rejects_every_initial_image_cut :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 17, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 header, _ := encode_header(h)
 digest: Digest
 copy(digest[:], header[112:])
 seal, _ := encode_seal(1, digest)
 copy(stream_fixture[:HEADER_BYTES], header[:])
 copy(stream_fixture[HEADER_BYTES:], seal[:])
 for cut in 0..<len(stream_fixture) {
  stream_cut = cut
  got, summary, ok := validate_stream_envelope(0, u64(cut), 0, {}, stream_read_fixture)
  testing.expect(t, !ok && got == (rs.Header{}) && summary == (Summary{}))
  got, summary, ok = validate_stream_envelope(0, u64(len(stream_fixture)), 0, {}, stream_read_fixture)
  testing.expect(t, !ok && got == (rs.Header{}) && summary == (Summary{}))
 }
 stream_cut = len(stream_fixture)
 got, summary, ok := validate_stream_envelope(0, u64(len(stream_fixture)), 1, digest, stream_read_fixture)
 testing.expect(t, ok && got == h && summary.revision == 1 && summary.digest == digest)
}

@(private)
Cancel_Fixture :: struct {calls, stop_at: int}
@(private)
cancel_fixture :: proc "contextless" (ctx: rawptr) -> bool {
 state := cast(^Cancel_Fixture)ctx
 state.calls += 1
 return state.calls == state.stop_at
}

@(test)
stream_replay_requires_valid_transitions :: proc(t: ^testing.T) {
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
 body := write_record_body(first.record)
 frame, digest, _ := encode_frame_envelope(body[:], prior)
 copy(stream_chain[:HEADER_BYTES], header[:])
 copy(stream_chain[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame[:])
 body = write_record_body(second.record)
 frame, digest, _ = encode_frame_envelope(body[:], digest)
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame[:])
 seal, _ := encode_seal(3, digest)
 copy(stream_chain[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 head, info, reason := replay_stream(0, u64(len(stream_chain)), h, plan, 0, {}, stream_chain_read, nil, nil, a, b)
 testing.expect(t, reason == .None && head == a && info.revision == 3 && b.revision == 0)
 // Cancel at every envelope and replay boundary. No provisional workspace
 // or summary may escape after an interrupted validation or replay.
 for stop in 1..=7 {
  cancel := Cancel_Fixture{stop_at = stop}
  cancelled_head, cancelled_info, cancelled := replay_stream(0, u64(len(stream_chain)), h, plan, 0, {}, stream_chain_read, nil, nil, a, b, cancel_fixture, &cancel)
  testing.expect(t, cancelled == .Cancelled && cancelled_head == nil && cancelled_info.revision == 0)
  testing.expect(t, a.revision == 0 && b.revision == 0)
 }
 second.record.now_ms = 1000
 body = write_record_body(second.record)
 body1 := write_record_body(first.record)
 _, digest1, _ := encode_frame_envelope(body1[:], prior)
 frame, digest, _ = encode_frame_envelope(body[:], digest1)
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame[:])
 seal, _ = encode_seal(3, digest)
 copy(stream_chain[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 head, _, reason = replay_stream(0, u64(len(stream_chain)), h, plan, 0, {}, stream_chain_read, nil, nil, a, b)
 testing.expect(t, reason == .Corrupt && head == nil && a.revision == 0 && b.revision == 0)
}

// Checksums alone must not admit an inconsistent terminal or records after it.
@(test)
stream_envelope_rejects_rehashed_terminal_bounds :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 first := rs.Record{identity = h.identity, expected = 1, revision = 2}
 copy(stream_chain[:HEADER_BYTES], header[:])
 for variant in 0..<9 {
  last := rs.Record{identity = h.identity, expected = 2, revision = 3, terminal = {identity = h.identity, revision = 3, cause = .Failed}}
  switch variant {
  case 1: last.terminal.used = 2
  case 2: last.terminal.highest_attempt = 5
  case 3: last.terminal.sink.size = 196634
  case 4: last.terminal.sink.hash[0] = 1
  case 5: last.terminal.sink.size = 1
  case 6: last.terminal.cause = .Succeeded
  case 7: last.terminal.decisive.attempt = 1
  case 8: last.terminal.uncertain_count = 1
  }
  body_a, body_b := write_record_body(first), write_record_body(last)
  frame_a, digest_a, _ := encode_frame_envelope(body_a[:], prior)
  frame_b, digest_b, _ := encode_frame_envelope(body_b[:], digest_a)
  seal, _ := encode_seal(3, digest_b)
  copy(stream_chain[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame_a[:])
  copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame_b[:])
  copy(stream_chain[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
  got, summary, ok := validate_stream_envelope(0, u64(len(stream_chain)), 3, digest_b, stream_chain_read)
  if variant == 0 {
   testing.expect(t, ok && got == h && summary.terminal == last.terminal && summary.digest == digest_b)
  } else {
   testing.expect(t, !ok && got == (rs.Header{}) && summary == (Summary{}))
  }
 }
}

@(test)
stream_terminal_metadata_requires_complete_canonical_chain :: proc(t: ^testing.T) {
 h := rs.Header{identity = {run_id = 9, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 10}
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 first := rs.Record{identity = h.identity, expected = 1, revision = 2}
 last := rs.Record{identity = h.identity, expected = 2, revision = 3, terminal = {identity = h.identity, revision = 3, cause = .Cancelled}}
 copy(stream_chain[:HEADER_BYTES], header[:])
 for scenario in 0..<4 {
  a, b := first, last
  if scenario == 1 {b.terminal.identity.run_id = 10}
  if scenario == 2 {b.terminal.revision = 2}
  if scenario == 3 {a.terminal = {identity = h.identity, revision = 2, cause = .Cancelled}}
  body_a, body_b := write_record_body(a), write_record_body(b)
  frame_a, digest_a, _ := encode_frame_envelope(body_a[:], prior)
  frame_b, digest_b, _ := encode_frame_envelope(body_b[:], digest_a)
  seal, _ := encode_seal(3, digest_b)
  copy(stream_chain[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame_a[:])
  copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame_b[:])
  copy(stream_chain[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
  got, summary, ok := validate_stream_envelope(0, u64(len(stream_chain)), 3, digest_b, stream_chain_read)
  if scenario == 0 {
   testing.expect(t, ok && got == h && summary.terminal == last.terminal && summary.digest == digest_b)
  } else {
   testing.expect(t, !ok && got == (rs.Header{}) && summary == (Summary{}))
  }
 }
}

@(private)
stream_read_error :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 return -1, false
}

@(private)
stream_read_eof :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 return 0, false
}

@(test)
stream_distinguishes_io_failure_from_truncation :: proc(t: ^testing.T) {
 _, _, io_reason := validate_stream_prefixes_checked(0, HEADER_BYTES+SEAL_BYTES, 0, {}, 0, nil, 0, nil, stream_read_error)
 _, _, eof_reason := validate_stream_prefixes_checked(0, HEADER_BYTES+SEAL_BYTES, 0, {}, 0, nil, 0, nil, stream_read_eof)
 testing.expect_value(t, io_reason, Reason.IO)
 testing.expect_value(t, eof_reason, Reason.Corrupt)
}

// A transient read failure must not be diagnosed as damaged durable history.
// Exercise both the envelope read and the second header read after validation.
@(private, thread_local) replay_read_calls: int
@(private, thread_local) replay_fail_call: int
@(private, thread_local) replay_fail_eof: bool
@(private)
replay_injected_read :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 replay_read_calls += 1
 if replay_read_calls == replay_fail_call {
  if replay_fail_eof {return 0, false}
  return -1, false
 }
 if write || offset < 0 || int(offset)+len(data) > len(stream_fixture) {return 0, false}
 copy(data, stream_fixture[int(offset):int(offset)+len(data)])
 return len(data), false
}

@(test)
stream_replay_distinguishes_read_failure_from_eof :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 header, _ := encode_header(h)
 digest: Digest
 copy(digest[:], header[112:])
 seal, _ := encode_seal(1, digest)
 copy(stream_fixture[:HEADER_BYTES], header[:])
 copy(stream_fixture[HEADER_BYTES:], seal[:])
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 fail_calls := [3]int{1, 3, 4}
 eof_cases := [2]bool{false, true}
 for fail_call in fail_calls {
  for eof in eof_cases {
   replay_read_calls = 0
   replay_fail_call = fail_call
   replay_fail_eof = eof
   head, summary, reason := replay_stream(0, u64(len(stream_fixture)), h, plan, 0, {}, replay_injected_read, nil, nil, a, b)
   want := Reason.IO
   if eof {want = .Corrupt}
   testing.expect_value(t, replay_read_calls, fail_call)
   testing.expect_value(t, reason, want)
   testing.expect(t, head == nil && summary == (Summary{}))
   testing.expect(t, a.revision == 0 && b.revision == 0 && a.header.identity.run_id == 0 && b.header.identity.run_id == 0)
  }
 }
}

@(private, thread_local) replay_chain_calls: int
@(private, thread_local) replay_chain_failure: int
@(private, thread_local) replay_chain_eof: bool
@(private)
replay_chain_injected_read :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 replay_chain_calls += 1
 if replay_chain_calls == replay_chain_failure {
  if replay_chain_eof {return 0, false}
  return -1, false
 }
 if write || offset < 0 || int(offset)+len(data) > len(stream_chain) {return 0, false}
 copy(data, stream_chain[int(offset):int(offset)+len(data)])
 return len(data), false
}

// Failure while rereading the second frame occurs after the first transition
// has been applied. Neither the partial state nor its scratch may escape.
@(test)
stream_replay_discards_applied_prefix_on_read_failure :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fc.Code.None)
 if plan == nil {return}
 defer fc.plan_release(&plan)
 h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 4, deadline_ms = 100}
 a, b := new(rs.Workspace), new(rs.Workspace)
 defer free(a); defer free(b)
 if !rs.create(a, plan, h) {testing.expect(t, false); return}
 first := rs.prepare(a, plan, h.identity, 1, {}, {event = {op = .Reserve}}, b)
 if first.status != .Prepared {testing.expect(t, false); return}
 second := rs.prepare(b, plan, h.identity, 2, {}, {event = {op = .Dispatch, key = b.active[0].key}}, a)
 if second.status != .Prepared {testing.expect(t, false); return}
 header, _ := encode_header(h)
 prior: Digest
 copy(prior[:], header[112:])
 body1, body2 := write_record_body(first.record), write_record_body(second.record)
 frame1, digest1, _ := encode_frame_envelope(body1[:], prior)
 frame2, digest2, _ := encode_frame_envelope(body2[:], digest1)
 seal, _ := encode_seal(3, digest2)
 copy(stream_chain[:HEADER_BYTES], header[:])
 copy(stream_chain[HEADER_BYTES:HEADER_BYTES+FRAME_BYTES], frame1[:])
 copy(stream_chain[HEADER_BYTES+FRAME_BYTES:HEADER_BYTES+2*FRAME_BYTES], frame2[:])
 copy(stream_chain[HEADER_BYTES+2*FRAME_BYTES:], seal[:])
 eof_cases := [2]bool{false, true}
 for eof in eof_cases {
  // Header, seal, one block of both frames, header again, then the replay
  // reads each frame by itself: call 6 is the second of those.
  replay_chain_calls, replay_chain_failure, replay_chain_eof = 0, 6, eof
  head, summary, reason := replay_stream(0, u64(len(stream_chain)), h, plan, 0, {}, replay_chain_injected_read, nil, nil, a, b)
  want := Reason.IO
  if eof {want = .Corrupt}
  testing.expect_value(t, replay_chain_calls, 6)
  testing.expect_value(t, reason, want)
  testing.expect(t, head == nil && summary == (Summary{}))
  testing.expect(t, a.revision == 0 && b.revision == 0 && a.active_n == 0 && b.active_n == 0)
  testing.expect(t, a.header.identity.run_id == 0 && b.header.identity.run_id == 0)
 }
 replay_chain_calls, replay_chain_failure = 0, 0
 head, summary, reason := replay_stream(0, u64(len(stream_chain)), h, plan, 0, {}, replay_chain_injected_read, nil, nil, a, b)
 testing.expect(t, reason == .None && head != nil && head.revision == 3 && summary.revision == 3)
}
