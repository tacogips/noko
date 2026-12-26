package runstore

import rs "../runstate"

// What the validating scan of the same pinned image established, for the one
// append that made it. `expected` of stage_append comes from that scan too.
@(private)
Scanned :: struct {
 header: rs.Header,
 pin:    Window_Pin,
}

// Copy a previously pinned image into an empty candidate, omitting its seal,
// then write the new frame and seal as one tail. The copy pass re-verifies the header and every frame envelope inline, so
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
 frames := Copy_Frames{source = source, candidate = candidate, last = expected.revision, header = header, contract = contract, mode = mode, transfer = transfer}
 terminal_seen := false
 // A scanned prefix that nothing samples between frames is read in the wide
 // block, as a recheck is. Only the block that is used takes stack.
 reason: Reason
 if trusted && cancel == nil {
  running, terminal_seen, reason = copy_frames(RECHECK_BLOCK, &frames, running, trusted, &pin, nil, nil)
 } else {
  running, terminal_seen, reason = copy_frames(FRAME_BLOCK, &frames, running, trusted, &pin, cancel, cancel_ctx)
 }
 if reason != .None {return {}, reason}
 if running != expected.digest {return {}, .Corrupt}
 if terminal_seen {return {}, .Frozen}
 if mode == .Window && !window_record_canonical(record, header, record.revision, pin) {return {}, .Invalid}
 prefix := u64(HEADER_BYTES)+(expected.revision-1)*FRAME_BYTES
 // The new frame and its seal are adjacent, so one checked transfer places both.
 tail: [FRAME_BYTES+SEAL_BYTES]u8
 copy(tail[:FRAME_BYTES], frame[:])
 copy(tail[FRAME_BYTES:], seal[:])
 if _, good := transfer_all(candidate, tail[:], prefix, true, transfer); !good {return {}, .IO}
 return {identity = expected.identity, revision = record.revision, digest = digest, terminal = record.terminal, mode = mode, contract = contract}, .None
}

@(private)
selected_terminal :: proc "contextless" (s: Summary) -> bool {return s.terminal.cause != .None}

// What the copy of one prefix reads, writes and judges.
@(private = "file")
Copy_Frames :: struct {
 source, candidate: i32,
 last:              u64, // revision of the last frame of the prefix
 header:            rs.Header,
 contract:          Contract,
 mode:              Image_Mode,
 transfer:          Transfer,
}

// The frames of revisions 2 to c.last, read and written FRAMES at a time. A
// block is written only up to what was checked: after a failed read the complete
// frames before it, after a defect the whole FRAME_BLOCK runs before it, so
// damage leaves the same candidate bytes for either block size. `digest` is the
// header's; the last frame's comes back with whether a decoded record ended the
// run. A carried scan (`trusted`) decodes nothing.
@(private = "file")
copy_frames :: proc($FRAMES: int, c: ^Copy_Frames, digest: Digest, trusted: bool, pin: ^Window_Pin, cancel: Cancel_Check, cancel_ctx: rawptr) -> (Digest, bool, Reason) {
 #assert(FRAMES % FRAME_BLOCK == 0)
 running := digest
 terminal_seen := false
 block: Frame_Block(FRAMES)
 for rev in u64(2)..=c.last {
  if cancel != nil && cancel(cancel_ctx) {return {}, false, .Cancelled}
  frame_read, r := block_frame(&block, c.source, rev, c.last, c.transfer)
  if r != .None {return {}, false, r}
  at := rev-block.first
  good := false
  if trusted {
   // `running` is the stored digest of the frame before, verified just now,
   // so both parts of the chain reach the hash in one update.
   next: Digest
   next, good = verify_mode_frame(frame_read, running, c.contract, c.mode, block_chain(&block, rev, running))
   running = next
  } else {
   next, prior_record, scanned_good := scan_frame(frame_read, running, c.header, rev, c.contract, c.mode, pin)
   good = scanned_good && !terminal_seen
   if good && prior_record.terminal.cause != .None {terminal_seen = true}
   running = next
  }
  if !good {
   // The checked runs of a wide block are still held. They are written before
   // the refusal, and a write that fails outranks the defect behind it.
   if !copy_held(c, &block, at - at % FRAME_BLOCK) {return {}, false, .IO}
   return {}, false, .Corrupt
  }
  if at == block.whole-1 && !copy_held(c, &block, block.whole) {return {}, false, .IO}
 }
 return running, terminal_seen, .None
}

// Writes the first `count` frames of the held block at their place in the
// candidate, in one checked transfer. Nothing is transferred for none.
@(private = "file")
copy_held :: proc(c: ^Copy_Frames, block: ^Frame_Block($FRAMES), count: u64) -> bool {
 if count == 0 {return true}
 offset := u64(HEADER_BYTES)+(block.first-2)*FRAME_BYTES
 held := block.bytes[size_of(Digest):]
 _, written := transfer_all(c.candidate, held[:count*FRAME_BYTES], offset, true, c.transfer)
 return written
}
