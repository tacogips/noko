package runstore

import rs "../runstate"

// The descriptor and its size must be independently pinned and revalidated by
// the caller. This validates the envelope only; replay is still required.
@(private)
validate_stream_envelope :: proc(fd: i32, size: u64, checkpoint_revision: u64, checkpoint: Digest, transfer: Transfer) -> (header: rs.Header, summary: Summary, ok: bool) {
 return validate_stream_prefixes(fd, size, checkpoint_revision, checkpoint, 0, nil, 0, nil, transfer)
}

@(private)
validate_stream_prefixes :: proc(fd: i32, size: u64, checkpoint_revision: u64, checkpoint: Digest, first_revision: u64, first: ^Digest, second_revision: u64, second: ^Digest, transfer: Transfer) -> (header: rs.Header, summary: Summary, ok: bool) {
 h, s, reason := validate_stream_prefixes_checked(fd, size, checkpoint_revision, checkpoint, first_revision, first, second_revision, second, transfer)
 return h, s, reason == .None
}

@(private)
validate_stream_prefixes_checked :: proc(fd: i32, size: u64, checkpoint_revision: u64, checkpoint: Digest, first_revision: u64, first: ^Digest, second_revision: u64, second: ^Digest, transfer: Transfer, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, observe: Observer = nil, observe_ctx: rawptr = nil) -> (header: rs.Header, summary: Summary, reason: Reason) {
 if cancel != nil && cancel(cancel_ctx) {return {}, {}, .Cancelled}
 if size < HEADER_BYTES+SEAL_BYTES || size > MAX_IMAGE_BYTES {return {}, {}, .Corrupt}
 hbytes: [HEADER_BYTES]u8
 if _, r := transfer_all_checked(fd, hbytes[:], 0, false, transfer); r != .None {return {}, {}, r}
 h, valid := decode_header(hbytes[:])
 if !valid {return {}, {}, .Corrupt}
 seal: [SEAL_BYTES]u8
 if _, r := transfer_all_checked(fd, seal[:], size-SEAL_BYTES, false, transfer); r != .None {return {}, {}, r}
 revision, sealed, valid_seal := decode_seal(seal[:], size)
 if !valid_seal || checkpoint_revision > revision {return {}, {}, .Corrupt}
 digest: Digest
 copy(digest[:], hbytes[112:144])
 first_value, second_value: Digest
 if checkpoint_revision == 1 && digest != checkpoint {return {}, {}, .Corrupt}
 if observe != nil {observe(observe_ctx, 1, digest, nil)}
 if first != nil && first_revision == 1 {first_value = digest}
 if second != nil && second_revision == 1 {second_value = digest}
 terminal := false
 terminal_metadata: rs.Terminal
 frame: [FRAME_BYTES]u8
 for rev in u64(2)..=revision {
  if cancel != nil && cancel(cancel_ctx) {return {}, {}, .Cancelled}
  offset := u64(HEADER_BYTES)+(rev-2)*FRAME_BYTES
  if _, r := transfer_all_checked(fd, frame[:], offset, false, transfer); r != .None {return {}, {}, r}
  next, good := verify_frame_envelope(frame[:], digest)
  if !good {return {}, {}, .Corrupt}
  record, decoded := read_record_body(frame[14:1056])
  if !decoded || record.identity != h.identity || record.expected != rev-1 || record.revision != rev || terminal || !canonical_record_slots(record, h, rev) {return {}, {}, .Corrupt}
  if record.terminal.cause != .None {
   if !canonical_terminal(record.terminal, h, rev) {return {}, {}, .Corrupt}
   terminal = true
   terminal_metadata = record.terminal
  }
  digest = next
  if observe != nil {observe(observe_ctx, rev, digest, &record)}
  if first != nil && first_revision == rev {first_value = digest}
  if second != nil && second_revision == rev {second_value = digest}
  if checkpoint_revision == rev && digest != checkpoint {return {}, {}, .Corrupt}
 }
 if cancel != nil && cancel(cancel_ctx) {return {}, {}, .Cancelled}
 if digest != sealed || (revision == rs.MAX_REVISION && !terminal) {return {}, {}, .Corrupt}
 // Prefixes are observations of a fully validated image, never of a partial
 // chain that subsequently fails the seal or another frame check.
 if first != nil && first_revision >= 1 && first_revision <= revision {first^ = first_value}
 if second != nil && second_revision >= 1 && second_revision <= revision {second^ = second_value}
 return h, {identity = h.identity, revision = revision, digest = digest, terminal = terminal_metadata}, .None
}
