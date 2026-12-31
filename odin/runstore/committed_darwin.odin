package runstore

import rs "../runstate"
import "core:sys/posix"

@(private)
native_release :: proc "contextless" (fd: i32, ctx: rawptr) -> bool {return posix.close(posix.FD(fd)) == .OK}

// Closes the image, when one was opened, and then the run directory, each once
// whatever the other does. False means a close failed.
@(private)
release_read :: proc "contextless" (image, dir: i32, release: Release, ctx: rawptr) -> bool {
 released := image < 0 || release(image, ctx)
 if !release(dir, ctx) {released = false}
 return released
}

// The status of a finished read once its descriptors are closed. A read that
// succeeded but did not close is an I/O failure with no revision; an earlier
// failure keeps its reason. Nothing may be published before this.
@(private)
settle_read :: proc "contextless" (read: Status, image, dir: i32, release: Release, ctx: rawptr) -> Status {
 status := read
 if !release_read(image, dir, release, ctx) && status.reason == .None {status.reason, status.revision = .IO, 0}
 return status
}

// Read a selected journal without taking the writer lock or issuing a sync.
// The borrowed root remains the caller's responsibility. final_check runs while
// all store descriptors are pinned, immediately before the journal name check.
// A read whose descriptors do not close is an I/O failure and publishes nothing.
committed :: proc(root: i32, id: u64, final_check: Cancel_Check = nil, ctx: rawptr = nil, observe: Observer = nil, observe_ctx: rawptr = nil, durable := false) -> (header: rs.Header, summary: Summary, status: Status) {
 return committed_releasing(root, id, final_check, ctx, observe, observe_ctx, durable, native_release, nil)
}

@(private)
committed_releasing :: proc(root: i32, id: u64, final_check: Cancel_Check, ctx: rawptr, observe: Observer, observe_ctx: rawptr, durable: bool, release: Release, release_ctx: rawptr, watch: ^Committed_Watch = nil) -> (header: rs.Header, summary: Summary, status: Status) {
 status.phase = .Read
 name, valid := run_name(id)
 if root < 0 || !valid {status.reason = .Invalid; return}
 uid := u32(posix.geteuid())
 meta, ok := fd_metadata(root)
 if !ok {status.reason = .IO; return}
 if !private_metadata(meta, .Directory, meta.device, uid, fd_acl_private(root)) {status.reason = .Policy; return}
 local, fs_ok := statfs_local(root)
 if !fs_ok {status.reason = .IO; return}
 if !local {status.reason = .Unsupported; return}
 raw: [17]u8
 copy(raw[:16], name[:])
 path := cstring(&raw[0])
 before_name: Metadata
 found_name := false
 for attempt in 0..=16 {
  entry: posix.stat_t
  if sys_lstatat(posix.FD(root), path, &entry) == .OK {
   before_name, found_name = stat_metadata(entry)
   if !found_name {status.reason = .Policy; return}
   break
  }
  err := io_errno()^
  if err == 2 {status.reason = .Missing; return}
  if err != 4 || attempt == 16 {status.reason = .IO; return}
 }
 if !found_name {status.reason = .IO; return}
 if !private_metadata(before_name, .Directory, meta.device, uid, true) {status.reason = .Policy; return}
 dir := sys_openat(posix.FD(root), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if dir < 0 {status.reason = checked_open_error(io_errno()^, true); return}
 image: i32 = -1
 h, s, read := committed_selected(root, id, i32(dir), path, meta, before_name, uid, &image, final_check, ctx, observe, observe_ctx, durable, watch)
 status = settle_read(read, image, i32(dir), release, release_ctx)
 if status.reason != .None {return}
 header, summary = h, s
 status.revision = s.revision
 return
}

// The read below the opened run directory. It opens the image into image^,
// which the caller closes, and closes neither descriptor itself.
@(private)
committed_selected :: proc(root: i32, id: u64, dir: i32, path: cstring, meta, before_name: Metadata, uid: u32, image: ^i32, final_check: Cancel_Check, ctx: rawptr, observe: Observer, observe_ctx: rawptr, durable: bool, watch: ^Committed_Watch = nil) -> (header: rs.Header, summary: Summary, status: Status) {
 status.phase = .Read
 opened, opened_ok := fd_metadata(dir)
 if !opened_ok {status.reason = .IO; return}
 if !same_inode(before_name, opened) {status.reason = .Ownership_Lost; return}
 reason := named_binding_reason(root, dir, path, .Directory, meta.device, uid)
 if reason != .None {status.reason = reason; return}
 kind := Entry_Kind.Watch_Image if watch != nil else Entry_Kind.Image
 fd, image_reason := open_selected_image(dir, meta.device, uid, kind)
 if image_reason != .None {status.reason = image_reason; return}
 image^ = fd
 before, found := fd_metadata(fd)
 if !found {status.reason = .IO; return}
 if durable {
  // Anchoring callers publish durable state that names this revision, so
  // the selected image and its directory entry must be durable first.
  status.phase = .Sync
  if r := sync_selected(fd, dir); r != .None {status.reason = r; return}
 }
 status.phase = .Validate
 h: rs.Header
 s: Summary
 read_reason: Reason
 if watch != nil {
  head: Stamp
  head, read_reason = fold_watch_image_from(before.size, watch.header, read_watch_descriptor, &fd, watch.visit, watch.ctx)
  h = watch.header
  s = {identity = head.identity, revision = head.revision, digest = head.digest,
       mode = .Window if h.watch == .Window else Image_Mode.Normal}
 } else {
  h, s, read_reason = validate_stream_prefixes_checked(fd, before.size, 0, {}, 0, nil, 0, nil, native_transfer, nil, nil, observe, observe_ctx)
 }
 if read_reason != .None {status.reason = read_reason; return}
 if h.identity.run_id != id {status.reason = .Identity_Mismatch; return}
 after, still_found := fd_metadata(fd)
 root_after, root_found := fd_metadata(root)
 if !still_found || !same_inode(before, after) || before.size != after.size || !root_found || !same_inode(meta, root_after) || !private_metadata(root_after, .Directory, meta.device, uid, fd_acl_private(root)) || !private_named_binding(root, dir, path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
 if final_check != nil && !final_check(ctx) {status.reason = .Ownership_Lost; return}
 root_final, root_final_found := fd_metadata(root)
 if !root_final_found || !same_inode(meta, root_final) || !private_metadata(root_final, .Directory, meta.device, uid, fd_acl_private(root)) {status.reason = .Ownership_Lost; return}
 final_meta, final_found := fd_metadata(fd)
 if !final_found || !same_inode(before, final_meta) || final_meta.size != before.size || !private_named_binding(root, dir, path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
 if !private_named_binding_size(dir, fd, "journal", kind, meta.device, uid, before.size) {status.reason = .Ownership_Lost; return}
 header, summary = h, s
 return
}

@(private)
Committed_Watch :: struct {
 header: rs.Header,
 visit: Watch_Image_Visit,
 ctx: rawptr,
}

// Read-only watch counterpart of committed. The caller verifies the
// enclosing binding and manifests, then supplies its selected-row visitor.
committed_watch :: proc(root: i32, expected: rs.Header, visit: Watch_Image_Visit, visit_ctx: rawptr,
                        final_check: Cancel_Check = nil, check_ctx: rawptr = nil) -> (Summary, Status) {
 if expected.watch == .Off || !rs.header_valid(expected) || visit == nil {
  return {}, {reason = .Invalid, phase = .Validate}
 }
 watch := Committed_Watch{expected, visit, visit_ctx}
 _, summary, status := committed_releasing(root, expected.identity.run_id, final_check, check_ctx,
                                           nil, nil, false, native_release, nil, &watch)
 return summary, status
}
