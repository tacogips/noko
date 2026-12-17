package runstore

import rs "../runstate"

// Copy a previously pinned image into an empty candidate, omitting its seal.
// The copy pass re-verifies the header and every frame envelope inline, so
// staging reads the source prefix exactly once. The caller must validate
// runstate semantics and both bindings, then prepare (sync and revalidate)
// and publish the candidate. This helper confers no commit authority.
@(private)
stage_append :: proc(source, candidate: i32, source_size: u64, expected: Summary, record: rs.Record, transfer: Transfer, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (Summary, Reason) {
 if source < 0 || candidate < 0 || source == candidate || transfer == nil {return {}, .Invalid}
 if expected.revision == 0 {return {}, .Invalid}
 want_size, size_valid := image_size(expected.revision)
 if !size_valid || source_size != want_size {return {}, .Corrupt}
 if selected_terminal(expected) {return {}, .Frozen}
 if expected.revision >= rs.MAX_REVISION {return {}, .Limit}
 // Decode the header from the copy pass before judging the record: a
 // damaged source image outranks a mismatched successor record.
 hbytes: [HEADER_BYTES]u8
 if _, r := transfer_all_checked(source, hbytes[:], 0, false, transfer); r != .None {return {}, r}
 header, decoded := decode_header(hbytes[:])
 if !decoded || header.identity != expected.identity {return {}, .Corrupt}
 if record.identity != expected.identity || record.expected != expected.revision || record.revision != expected.revision+1 {return {}, .Invalid}
 if !canonical_record_slots(record, header, record.revision) {return {}, .Invalid}
 body := write_record_body(record)
 frame, digest, ok := encode_frame_envelope(body[:], expected.digest)
 if !ok {return {}, .Invalid}
 seal, seal_ok := encode_seal(record.revision, digest)
 if !seal_ok {return {}, .Invalid}
 if _, good := transfer_all(candidate, hbytes[:], 0, true, transfer); !good {return {}, .IO}
 running: Digest
 copy(running[:], hbytes[112:])
 terminal_seen := false
 frame_buf: [FRAME_BYTES]u8
 for rev in u64(2)..=expected.revision {
  if cancel != nil && cancel(cancel_ctx) {return {}, .Cancelled}
  offset := u64(HEADER_BYTES)+(rev-2)*FRAME_BYTES
  if _, r := transfer_all_checked(source, frame_buf[:], offset, false, transfer); r != .None {return {}, r}
  next, good := verify_frame_envelope(frame_buf[:], running)
  if !good {return {}, .Corrupt}
  prior_record, body_ok := read_record_body(frame_buf[14:1056])
  if !body_ok || prior_record.identity != header.identity || prior_record.expected != rev-1 || prior_record.revision != rev || terminal_seen || !canonical_record_slots(prior_record, header, rev) {return {}, .Corrupt}
  if prior_record.terminal.cause != .None {
   if !canonical_terminal(prior_record.terminal, header, rev) {return {}, .Corrupt}
   terminal_seen = true
  }
  if _, written := transfer_all(candidate, frame_buf[:], offset, true, transfer); !written {return {}, .IO}
  running = next
 }
 if running != expected.digest {return {}, .Corrupt}
 if terminal_seen {return {}, .Frozen}
 prefix := u64(HEADER_BYTES)+(expected.revision-1)*FRAME_BYTES
 if _, good := transfer_all(candidate, frame[:], prefix, true, transfer); !good {return {}, .IO}
 if _, good := transfer_all(candidate, seal[:], prefix+FRAME_BYTES, true, transfer); !good {return {}, .IO}
 return {identity = expected.identity, revision = record.revision, digest = digest, terminal = record.terminal}, .None
}

@(private)
selected_terminal :: proc "contextless" (s: Summary) -> bool {return s.terminal.cause != .None}
