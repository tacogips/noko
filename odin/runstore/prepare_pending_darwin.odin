package runstore

import rs "../runstate"
import "core:sys/posix"

// One candidate synchronization: file flush plus volume flush. Package
// tests inject failures through this seam; production always uses
// native_pre_sync. Private so external importers cannot skip the barriers.
@(private)
Sync_Fn :: #type proc "contextless" (fd: i32) -> Reason

@(private)
native_pre_sync :: proc "contextless" (fd: i32) -> Reason {
 if posix.fsync(posix.FD(fd)) != .OK {return .IO}
 return fullsync(fd)
}

// Flush the candidate, then validate the complete synced image once. The
// caller retains the descriptor, checks owner and directory bindings, and
// must close it once and recheck the name before attempting rename. `pin_out`
// receives the window pin of the validated image, only on success.
//
// `prior` holds what the caller's own appends verified for the nonterminal
// window image this candidate extends by one frame. Every byte is still read
// and the whole chain, the predecessor checkpoint and the seal recomputed, but
// only the final record is decoded. Without it, with a cancel callback, or when
// it does not describe the predecessor of `expected`, every record is decoded.
@(private)
prepare_pending :: proc(dir, fd: i32, device: u64, uid: u32, expected_header: rs.Header, expected: Summary, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, sync: Sync_Fn = nil, pin_out: ^Window_Pin = nil, prior: Maybe(Verified_Tail) = nil, watch: Watch_Append = {}) -> Reason {
 // This descriptor was already created and verified by this owner. Losing
 // its binding is ambiguity in an in-flight publication, not an initial
 // policy rejection; callers must revoke the owner and cursor.
 kind := Entry_Kind.Watch_Image if expected_header.watch != .Off else Entry_Kind.Image
 if !private_named_binding(dir, fd, "pending", kind, device, uid) {return .Ownership_Lost}
 before, ok := fd_metadata(fd)
 if !ok {return .IO}
 if r := (sync != nil ? sync(fd) : native_pre_sync(fd)); r != .None {return r}
 if !private_named_binding(dir, fd, "pending", kind, device, uid) {return .Ownership_Lost}
 after, found := fd_metadata(fd)
 if !found || !same_inode(before, after) || before.size != after.size {return .Ownership_Lost}
 if expected_header.watch != .Off {
  visit := watch.visit
  if expected.revision == 1 {
   visit = refuse_watch_initial_record
  } else if visit == nil {
   return .Invalid
  }
  image := fd
  head, reason := fold_watch_image_from(after.size, expected_header, read_watch_descriptor, &image,
                                       visit, watch.ctx, cancel, cancel_ctx)
  if reason != .None {return reason}
  if head.revision != expected.revision || head.identity != expected.identity || head.digest != expected.digest {
   return .Corrupt
  }
  return .None
 }
 pin: Window_Pin
 if tail, have := prior.?; have && cancel == nil && extends_tail(expected_header, expected, tail) {
  pin = tail.pin
  if r := validate_successor(fd, after.size, expected_header, expected, tail.summary, &pin); r != .None {return r}
 } else {
  header, summary, valid := validate_stream_prefixes_checked(fd, after.size, 0, {}, 0, nil, 0, nil, native_transfer, cancel, cancel_ctx, pin_out = &pin)
  if valid != .None {return valid}
  if header != expected_header || summary != expected {return .Corrupt}
 }
 if pin_out != nil {pin_out^ = pin}
 return .None
}

// Whether `tail` describes the nonterminal window image of exactly one revision
// before `expected`, under the same header.
@(private)
extends_tail :: proc "contextless" (header: rs.Header, expected: Summary, tail: Verified_Tail) -> bool {
 before := tail.summary
 return tail.header == header && expected.identity == header.identity && before.identity == header.identity &&
        expected.mode == .Window && before.mode == .Window && expected.contract == before.contract &&
        before.terminal.cause == .None && expected.revision > before.revision && expected.revision-before.revision == 1
}

// The candidate over a verified predecessor: one direct check of every frame,
// bound to the predecessor digest and to the successor seal, then the record
// rules of the one new frame. `pin` is the predecessor's on entry.
@(private)
validate_successor :: proc(fd: i32, size: u64, header: rs.Header, expected: Summary, before: Summary, pin: ^Window_Pin) -> Reason {
 last: [FRAME_BYTES]u8
 if r := recheck_stream(fd, size, before.revision, before.digest, header, expected, native_transfer, last = &last); r != .None {return r}
 record, accepted := scan_body(last[:], header, expected.revision, expected.contract, pin)
 if !accepted || record.terminal != expected.terminal {return .Corrupt}
 if expected.revision == rs.MAX_REVISION && record.terminal.cause == .None {return .Corrupt}
 return .None
}


@(private = "file")
refuse_watch_initial_record :: proc(_: rawptr, _, _, _: Digest, _: rs.Record) -> bool {return false}
