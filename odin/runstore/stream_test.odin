package runstore

import "core:testing"
import rs "../runstate"
import fr "../flowrun"

@(private) stream_fixture: [HEADER_BYTES+SEAL_BYTES]u8
@(private) stream_cut: int
@(private)
stream_read_fixture :: proc "contextless" (fd: i32, data: []u8, offset: i64, write: bool) -> (int, bool) {
 if write || offset < 0 || offset >= i64(stream_cut) {return 0, false}
 n := min(len(data), min(7, stream_cut-int(offset)))
 copy(data[:n], stream_fixture[int(offset):int(offset)+n])
 return n, false
}

@(private) replay_seal_reads: int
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
 plan, code := fr.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fr.Code.None)
 if plan == nil {return}
 defer fr.plan_release(&plan)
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

@(private) stream_chain: [HEADER_BYTES+2*FRAME_BYTES+SEAL_BYTES]u8
@(private) stream_chain_cut: int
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

@(test)
stream_replay_requires_valid_transitions :: proc(t: ^testing.T) {
 json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
 plan, code := fr.plan_compile(transmute([]u8)json, context.allocator)
 testing.expect_value(t, code, fr.Code.None)
 if plan == nil {return}
 defer fr.plan_release(&plan)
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
