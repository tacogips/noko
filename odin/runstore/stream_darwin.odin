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
validate_stream_prefixes_checked :: proc(fd: i32, size: u64, checkpoint_revision: u64, checkpoint: Digest, first_revision: u64, first: ^Digest, second_revision: u64, second: ^Digest, transfer: Transfer, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, observe: Observer = nil, observe_ctx: rawptr = nil, pin_out: ^Window_Pin = nil) -> (header: rs.Header, summary: Summary, reason: Reason) {
 if cancel != nil && cancel(cancel_ctx) {return {}, {}, .Cancelled}
 if size < HEADER_BYTES+SEAL_BYTES || size > MAX_IMAGE_BYTES {return {}, {}, .Corrupt}
 hbytes: [HEADER_BYTES]u8
 if _, r := transfer_all_checked(fd, hbytes[:], 0, false, transfer); r != .None {return {}, {}, r}
 h, contract, mode, valid := decode_header_row(hbytes[:])
 if !valid {return {}, {}, .Corrupt}
 pin := window_pin_start(mode)
 seal: [SEAL_BYTES]u8
 if _, r := transfer_all_checked(fd, seal[:], size-SEAL_BYTES, false, transfer); r != .None {return {}, {}, r}
 revision, sealed, valid_seal := decode_seal(seal[:], size, contract)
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
 block: Frame_Block(FRAME_BLOCK)
 for rev in u64(2)..=revision {
  if cancel != nil && cancel(cancel_ctx) {return {}, {}, .Cancelled}
  frame, r := block_frame(&block, fd, rev, revision, transfer)
  if r != .None {return {}, {}, r}
  next, record, good := scan_frame(frame, digest, h, rev, contract, mode, &pin)
  if !good || terminal {return {}, {}, .Corrupt}
  if record.terminal.cause != .None {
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
 if pin_out != nil {pin_out^ = pin}
 return h, {identity = h.identity, revision = revision, digest = digest, terminal = terminal_metadata, mode = mode, contract = contract}, .None
}

// The same pinned image once more, after a barrier. Every byte is read again and
// the chain recomputed, but no record body is decoded: the sealed final digest
// commits to every byte of every frame, so a match proves that the frames are the
// ones `first` was decoded from, and only then do those facts stand. The observer
// sees every verified frame with a nil record. `last` receives the verified final
// frame of an image that holds at least one.
@(private)
recheck_stream :: proc(fd: i32, size: u64, checkpoint_revision: u64, checkpoint: Digest, header: rs.Header, first: Summary, transfer: Transfer, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, observe: Observer = nil, observe_ctx: rawptr = nil, last: ^[FRAME_BYTES]u8 = nil) -> Reason {
 if cancel != nil && cancel(cancel_ctx) {return .Cancelled}
 if size < HEADER_BYTES+SEAL_BYTES || size > MAX_IMAGE_BYTES {return .Corrupt}
 hbytes: [HEADER_BYTES]u8
 if _, r := transfer_all_checked(fd, hbytes[:], 0, false, transfer); r != .None {return r}
 h, contract, mode, valid := decode_header_row(hbytes[:])
 if !valid || h != header || contract != first.contract || mode != first.mode {return .Corrupt}
 seal: [SEAL_BYTES]u8
 if _, r := transfer_all_checked(fd, seal[:], size-SEAL_BYTES, false, transfer); r != .None {return r}
 revision, sealed, valid_seal := decode_seal(seal[:], size, contract)
 if !valid_seal || revision != first.revision || sealed != first.digest || checkpoint_revision > revision {return .Corrupt}
 digest: Digest
 copy(digest[:], hbytes[112:144])
 if checkpoint_revision == 1 && digest != checkpoint {return .Corrupt}
 // A cancel callback is sampled and an observer called once per frame, and
 // they keep the small block. Without them nothing runs between the frames.
 reason: Reason
 if cancel == nil && observe == nil {
  digest, reason = recheck_frames(RECHECK_BLOCK, fd, revision, checkpoint_revision, checkpoint, contract, mode, digest, transfer, nil, nil, nil, nil, last)
 } else {
  digest, reason = recheck_frames(FRAME_BLOCK, fd, revision, checkpoint_revision, checkpoint, contract, mode, digest, transfer, cancel, cancel_ctx, observe, observe_ctx, last)
 }
 if reason != .None {return reason}
 if cancel != nil && cancel(cancel_ctx) {return .Cancelled}
 if digest != first.digest {return .Corrupt}
 return .None
}

// The frames of one recheck, read FRAMES at a time. `digest` is the header's;
// the digest of the last frame comes back. Its own procedure, so that only the
// block that is used takes stack.
@(private)
recheck_frames :: proc($FRAMES: int, fd: i32, revision, checkpoint_revision: u64, checkpoint: Digest, contract: Contract, mode: Image_Mode, digest: Digest, transfer: Transfer, cancel: Cancel_Check, cancel_ctx: rawptr, observe: Observer, observe_ctx: rawptr, last: ^[FRAME_BYTES]u8) -> (Digest, Reason) {
 digest := digest
 // Without a callback the digest of a frame still lies in front of the next
 // one of the same block, so only the first frame of a block takes two updates.
 joined := cancel == nil && observe == nil
 block: Frame_Block(FRAMES)
 for rev in u64(2)..=revision {
  if cancel != nil && cancel(cancel_ctx) {return {}, .Cancelled}
  frame, r := block_frame(&block, fd, rev, revision, transfer)
  if r != .None {return {}, r}
  chained: []u8
  if joined && rev > block.first {
   at := int(rev-block.first)*FRAME_BYTES
   chained = block.bytes[at-size_of(Digest):at+FRAME_BYTES-size_of(Digest)]
  }
  next, good := verify_mode_frame(frame, digest, contract, mode, chained)
  if !good {return {}, .Corrupt}
  digest = next
  if last != nil && rev == revision {copy(last[:], frame)}
  if observe != nil {observe(observe_ctx, rev, digest, nil)}
  if checkpoint_revision == rev && digest != checkpoint {return {}, .Corrupt}
 }
 return digest, .None
}
