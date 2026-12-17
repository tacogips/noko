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
 if size < HEADER_BYTES+SEAL_BYTES || size > MAX_IMAGE_BYTES {return {}, {}, false}
 hbytes: [HEADER_BYTES]u8
 if _, good := transfer_all(fd, hbytes[:], 0, false, transfer); !good {return {}, {}, false}
 h, valid := decode_header(hbytes[:])
 if !valid {return {}, {}, false}
 seal: [SEAL_BYTES]u8
 if _, good := transfer_all(fd, seal[:], size-SEAL_BYTES, false, transfer); !good {return {}, {}, false}
 revision, sealed, valid_seal := decode_seal(seal[:], size)
 if !valid_seal || checkpoint_revision > revision {return {}, {}, false}
 digest: Digest
 copy(digest[:], hbytes[112:144])
 if checkpoint_revision == 1 && digest != checkpoint {return {}, {}, false}
 if first != nil && first_revision == 1 {first^ = digest}
 if second != nil && second_revision == 1 {second^ = digest}
 terminal := false
 terminal_metadata: rs.Terminal
 frame: [FRAME_BYTES]u8
 for rev in u64(2)..=revision {
  offset := u64(HEADER_BYTES)+(rev-2)*FRAME_BYTES
  if _, good := transfer_all(fd, frame[:], offset, false, transfer); !good {return {}, {}, false}
  next, good := verify_frame_envelope(frame[:], digest)
  if !good {return {}, {}, false}
  record, decoded := read_record_body(frame[14:1056])
  if !decoded || record.identity != h.identity || record.expected != rev-1 || record.revision != rev || terminal || !canonical_record_slots(record) {return {}, {}, false}
  if record.terminal.cause != .None {
   if record.terminal.identity != h.identity || record.terminal.revision != rev {return {}, {}, false}
   terminal = true
   terminal_metadata = record.terminal
  }
  digest = next
  if first != nil && first_revision == rev {first^ = digest}
  if second != nil && second_revision == rev {second^ = digest}
  if checkpoint_revision == rev && digest != checkpoint {return {}, {}, false}
 }
 if digest != sealed || (revision == rs.MAX_REVISION && !terminal) {return {}, {}, false}
 return h, {identity = h.identity, revision = revision, digest = digest, terminal = terminal_metadata}, true
}
