package runstore

import rs "../runstate"

// What the validating scan of the same pinned image established, for the one
// append that made it. `expected` of stage_append comes from that scan too.
@(private)
Scanned :: struct {
 header: rs.Header,
 pin:    Window_Pin,
}

// Copy a previously pinned image into an empty candidate, omitting its seal.
// The copy pass re-verifies the header and every frame envelope inline, so
// staging reads the source prefix exactly once. With `scanned`, the records are
// not decoded a second time: every frame byte is still checked against the
// chain, and a chain that ends at the scanned digest holds the records the scan
// decoded. The caller must validate runstate semantics and both bindings, then
// prepare (sync and revalidate) and publish the candidate. This helper confers
// no commit authority.
@(private)
stage_append :: proc(source, candidate: i32, source_size: u64, expected: Summary, record: rs.Record, transfer: Transfer, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, scanned: Maybe(Scanned) = nil) -> (Summary, Reason) {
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
 header, contract, mode, decoded := decode_header_row(hbytes[:])
 if !decoded || header.identity != expected.identity || contract != expected.contract || mode != expected.mode {return {}, .Corrupt}
 prior, trusted := scanned.?
 if trusted && header != prior.header {return {}, .Corrupt}
 if record.identity != expected.identity || record.expected != expected.revision || record.revision != expected.revision+1 {return {}, .Invalid}
 // A window record is judged against the pin of its prefix after the copy.
 if mode == .Normal && !canonical_record_slots(record, header, record.revision, {}, contract) {return {}, .Invalid}
 pin := prior.pin if trusted else window_pin_start(mode)
 body := write_record_body(record)
 frame: [FRAME_BYTES]u8
 digest: Digest
 ok: bool
 if mode == .Window {
  frame, digest, ok = encode_frame_version(body[:], expected.digest, IMAGE_VERSION_WINDOW)
 } else {
  frame, digest, ok = encode_frame_envelope(body[:], expected.digest, contract)
 }
 if !ok {return {}, .Invalid}
 seal, seal_ok := encode_seal(record.revision, digest, contract)
 if !seal_ok {return {}, .Invalid}
 if _, good := transfer_all(candidate, hbytes[:], 0, true, transfer); !good {return {}, .IO}
 running: Digest
 copy(running[:], hbytes[112:])
 terminal_seen := false
 block: Frame_Block(FRAME_BLOCK)
 for rev in u64(2)..=expected.revision {
  if cancel != nil && cancel(cancel_ctx) {return {}, .Cancelled}
  frame_read, r := block_frame(&block, source, rev, expected.revision, transfer)
  if r != .None {return {}, r}
  if trusted {
   // `running` is the stored digest of the frame before, verified just now,
   // so within a block both parts of the chain reach the hash in one update.
   next, good := verify_mode_frame(frame_read, running, contract, mode, block_chain(&block, rev))
   if !good {return {}, .Corrupt}
   running = next
  } else {
   next, prior_record, good := scan_frame(frame_read, running, header, rev, contract, mode, &pin)
   if !good || terminal_seen {return {}, .Corrupt}
   if prior_record.terminal.cause != .None {terminal_seen = true}
   running = next
  }
  // The block is written once all the frames it holds were checked.
  if rev == block.first+block.whole-1 {
   offset := u64(HEADER_BYTES)+(block.first-2)*FRAME_BYTES
   if _, written := transfer_all(candidate, block.bytes[:block.whole*FRAME_BYTES], offset, true, transfer); !written {return {}, .IO}
  }
 }
 if running != expected.digest {return {}, .Corrupt}
 if terminal_seen {return {}, .Frozen}
 if mode == .Window && !window_record_canonical(record, header, record.revision, pin) {return {}, .Invalid}
 prefix := u64(HEADER_BYTES)+(expected.revision-1)*FRAME_BYTES
 if _, good := transfer_all(candidate, frame[:], prefix, true, transfer); !good {return {}, .IO}
 if _, good := transfer_all(candidate, seal[:], prefix+FRAME_BYTES, true, transfer); !good {return {}, .IO}
 return {identity = expected.identity, revision = record.revision, digest = digest, terminal = record.terminal, mode = mode, contract = contract}, .None
}

@(private)
selected_terminal :: proc "contextless" (s: Summary) -> bool {return s.terminal.cause != .None}
