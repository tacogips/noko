package runstore

import rs "../runstate"
import "core:sys/posix"

// Inspect returns structural metadata only; it never grants a replay cursor.
// A zero checkpoint revision disables the optional checkpoint comparison.
inspect :: proc(owner: ^Owner, token: u64, identity: rs.Identity, checkpoint_revision: u64, checkpoint: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (summary: Summary, status: Status) {
 return inspect_selected(owner, token, identity, checkpoint_revision, checkpoint, cancel, cancel_ctx, nil, sync_selected)
}

// Every inspection closes the image and then the run directory, each once, before
// it publishes anything. A read whose descriptors do not close is an I/O failure
// with no summary and no revision; an earlier failure keeps its own reason.
// `release` is that close, and a test replaces it.

// inspect of the head the caller holds as its live cursor, at its own stamp. For
// the cursor of a nonterminal window append the facts that append verified are
// reused: both passes around the barrier still read every byte and recompute the
// chain and the seal, and no record is decoded. Every other query, and every
// image that is not the verified one, is inspect. It grants nothing.
inspect_live :: proc(owner: ^Owner, token: u64, identity: rs.Identity, stamp: Stamp, head: ^rs.Workspace) -> (summary: Summary, status: Status) {
 return inspect_live_through(owner, token, identity, stamp, head, sync_selected)
}

@(private)
inspect_live_through :: proc(owner: ^Owner, token: u64, identity: rs.Identity, stamp: Stamp, head: ^rs.Workspace, barrier: Barrier, release: Release = native_release, release_ctx: rawptr = nil) -> (summary: Summary, status: Status) {
 known: Maybe(Verified_Tail)
 if identity == stamp.identity && cursor_valid(owner, token, i32(posix.getpid()), stamp, head) {
  if tail := owner.verified; tail.live && tail.stamp == stamp && tail.head == head && tail.header == head.header &&
     tail.summary.mode == .Window && tail.summary.terminal.cause == .None {
   known = tail
  }
 }
 return inspect_selected(owner, token, identity, stamp.revision, stamp.digest, nil, nil, known, barrier, release, release_ctx)
}

@(private)
inspect_selected :: proc(owner: ^Owner, token: u64, identity: rs.Identity, checkpoint_revision: u64, checkpoint: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, known: Maybe(Verified_Tail), barrier: Barrier, release: Release = native_release, release_ctx: rawptr = nil) -> (summary: Summary, status: Status) {
 status.phase = .Read
 dir, opened := open_run_directory(owner, token, identity.run_id)
 if opened.reason != .None {return {}, opened}
 image: i32 = -1
 result, read := inspect_opened(owner, token, identity, checkpoint_revision, checkpoint, cancel, cancel_ctx, known, barrier, dir, &image)
 status = inspect_released(owner, read, image, dir, release, release_ctx)
 if status.reason != .None {return}
 summary = result
 return
}

// Closes what an inspection opened and settles its status. Ownership loss still
// revokes the owner's cursor, after the descriptors are closed.
@(private = "file")
inspect_released :: proc(owner: ^Owner, read: Status, image, dir: i32, release: Release, release_ctx: rawptr) -> Status {
 status := settle_read(read, image, dir, release, release_ctx)
 if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
 return status
}

// The inspection below the opened run directory. It opens the image into image^,
// which the caller closes, and closes neither descriptor itself.
@(private = "file")
inspect_opened :: proc(owner: ^Owner, token: u64, identity: rs.Identity, checkpoint_revision: u64, checkpoint: Digest, cancel: Cancel_Check, cancel_ctx: rawptr, known: Maybe(Verified_Tail), barrier: Barrier, dir: i32, image: ^i32) -> (summary: Summary, status: Status) {
 status.phase = .Read
 fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
 if reason != .None {status.reason = reason; return}
 image^ = fd
 status.phase = .Validate
 header, result, valid := validate_selected(dir, fd, owner.root_device, owner.root_uid, checkpoint_revision, checkpoint, cancel, cancel_ctx, known = known, barrier = barrier)
 if valid != .None {status.reason = valid; return}
 if header.identity != identity {status.reason = .Identity_Mismatch; return}
 if reason = validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 name, _ := run_name(identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {
  status.reason = .Ownership_Lost
  return
 }
 if cancel != nil && cancel(cancel_ctx) {status.reason = .Cancelled; return}
 summary = result
 status.revision = result.revision
 return
}

// The reopen barrier of sync_selected; a test fails or interleaves it.
@(private)
Barrier :: proc "contextless" (file, directory: i32) -> Reason

// inspect for one case only: `successor` is the cursor a definite window append
// installed on `head` over `predecessor`. The append read its candidate back,
// checked every frame and decoded its new record; the earlier records were
// decoded when their own image was verified. The successor digest commits to
// those bytes, so both passes here recompute the chain without decoding the
// prefix again.
// Both are bound to the successor digest and to the predecessor's as checkpoint.
// With the facts that append left for this cursor, and no cancel callback, no
// record is decoded. Otherwise only the final record is, from the first pass,
// for the terminal facts.
// Every other query, and every cold one, is inspect.
inspect_successor :: proc(owner: ^Owner, token: u64, predecessor, successor: Stamp, head: ^rs.Workspace, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (summary: Summary, status: Status) {
 return inspect_successor_through(owner, token, predecessor, successor, head, sync_selected, cancel, cancel_ctx)
}

@(private)
inspect_successor_through :: proc(owner: ^Owner, token: u64, predecessor, successor: Stamp, head: ^rs.Workspace, barrier: Barrier, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, release: Release = native_release, release_ctx: rawptr = nil) -> (summary: Summary, status: Status) {
 status.phase = .Read
 if !cursor_valid(owner, token, i32(posix.getpid()), successor, head) || predecessor.identity != successor.identity ||
    predecessor.revision < 1 || predecessor.revision >= successor.revision || successor.revision-predecessor.revision != 1 {
  status.reason = .Stale
  return
 }
 // The terminal facts of the append that installed this very cursor. It keeps
 // them only for a nonterminal window image, after decoding its new record.
 known := false
 if tail := owner.verified; cancel == nil && tail.live && tail.stamp == successor && tail.head == head && tail.header == head.header {
  s := tail.summary
  known = s.identity == successor.identity && s.revision == successor.revision && s.digest == successor.digest &&
          s.mode == .Window && s.contract == .V1 && s.terminal == (rs.Terminal{})
 }
 dir, opened := open_run_directory(owner, token, successor.identity.run_id)
 if opened.reason != .None {return {}, opened}
 image: i32 = -1
 result, read := successor_opened(owner, token, predecessor, successor, head, known, barrier, cancel, cancel_ctx, dir, &image)
 status = inspect_released(owner, read, image, dir, release, release_ctx)
 if status.reason != .None {return}
 summary = result
 return
}

// The successor inspection below the opened run directory, like inspect_opened.
@(private = "file")
successor_opened :: proc(owner: ^Owner, token: u64, predecessor, successor: Stamp, head: ^rs.Workspace, known: bool, barrier: Barrier, cancel: Cancel_Check, cancel_ctx: rawptr, dir: i32, image: ^i32) -> (summary: Summary, status: Status) {
 status.phase = .Read
 fd, reason := open_selected_image(dir, owner.root_device, owner.root_uid)
 if reason != .None {status.reason = reason; return}
 image^ = fd
 status.phase = .Validate
 if !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {status.reason = .Ownership_Lost; return}
 before, ok := fd_metadata(fd)
 if !ok {status.reason = .IO; return}
 expected := Summary{identity = successor.identity, revision = successor.revision, digest = successor.digest, mode = .Window, contract = .V1}
 tail: [FRAME_BYTES]u8
 if r := recheck_stream(fd, before.size, predecessor.revision, predecessor.digest, head.header, expected, native_transfer, cancel, cancel_ctx, last = &tail); r != .None {status.reason = r; return}
 // A known successor is nonterminal, and the recheck above matched its digest,
 // which commits to every byte of the record the append decoded.
 if !known {
  record, decoded := read_record_body(tail[14:1056], expected.contract)
  if !decoded || record.identity != head.header.identity || record.expected != successor.revision-1 || record.revision != successor.revision {status.reason = .Corrupt; return}
  expected.terminal = record.terminal
 }
 if r := barrier(fd, dir); r != .None {status.reason = r; return}
 if !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {status.reason = .Ownership_Lost; return}
 after, found := fd_metadata(fd)
 if !found || !same_inode(before, after) || before.size != after.size {status.reason = .Ownership_Lost; return}
 if r := recheck_stream(fd, after.size, predecessor.revision, predecessor.digest, head.header, expected, native_transfer, cancel, cancel_ctx); r != .None {status.reason = r; return}
 if reason = validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 name, _ := run_name(successor.identity.run_id)
 raw: [17]u8
 copy(raw[:16], name[:])
 if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, owner.root_device, owner.root_uid) ||
    !private_named_binding(dir, fd, "journal", .Image, owner.root_device, owner.root_uid) {
  status.reason = .Ownership_Lost
  return
 }
 if cancel != nil && cancel(cancel_ctx) {status.reason = .Cancelled; return}
 summary = expected
 status.revision = expected.revision
 return
}
