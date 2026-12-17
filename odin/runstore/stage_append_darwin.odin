package runstore

import rs "../runstate"

// Copy a previously pinned image into an empty candidate, omitting its seal.
// The caller must validate runstate semantics and both bindings, then prepare
// and publish the candidate. This helper itself confers no commit authority.
@(private)
stage_append :: proc(source, candidate: i32, source_size: u64, expected: Summary, record: rs.Record, transfer: Transfer) -> (Summary, Reason) {
 if source < 0 || candidate < 0 || source == candidate || transfer == nil {return {}, .Invalid}
 header, selected, validation := validate_stream_prefixes_checked(source, source_size, expected.revision, expected.digest, 0, nil, 0, nil, transfer)
 if validation != .None {return {}, validation}
 if selected != expected {return {}, .Stale}
 if selected.terminal.cause != .None {return {}, .Frozen}
 if selected.revision >= rs.MAX_REVISION {return {}, .Limit}
 if record.identity != selected.identity || record.expected != selected.revision || record.revision != selected.revision+1 || !canonical_record_slots(record) {return {}, .Invalid}
 body := write_record_body(record)
 frame, digest, ok := encode_frame_envelope(body[:], selected.digest)
 if !ok {return {}, .Invalid}
 seal, seal_ok := encode_seal(record.revision, digest)
 if !seal_ok {return {}, .Invalid}
 // Recheck the copied chain by validating the completed candidate below.
 buffer: [4096]u8
 prefix := source_size-SEAL_BYTES
 for offset := u64(0); offset < prefix; {
  n := int(min(u64(len(buffer)), prefix-offset))
  if _, r := transfer_all_checked(source, buffer[:n], offset, false, transfer); r != .None {return {}, r}
  if _, good := transfer_all(candidate, buffer[:n], offset, true, transfer); !good {return {}, .IO}
  offset += u64(n)
 }
 if _, good := transfer_all(candidate, frame[:], prefix, true, transfer); !good {return {}, .IO}
 if _, good := transfer_all(candidate, seal[:], prefix+FRAME_BYTES, true, transfer); !good {return {}, .IO}
 result := Summary{identity = selected.identity, revision = record.revision, digest = digest, terminal = record.terminal}
 h2, actual, verification := validate_stream_prefixes_checked(candidate, source_size+FRAME_BYTES, selected.revision, selected.digest, 0, nil, 0, nil, transfer)
 if verification != .None {return {}, verification}
 if h2 != header || actual != result {return {}, .Corrupt}
 return result, .None
}
