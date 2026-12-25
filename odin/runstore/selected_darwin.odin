package runstore

import rs "../runstate"

// Validate a pinned selected image across the reopen durability barrier: decoded
// once before it, then re-read and matched by its chain after it. Nothing is kept
// between calls. The caller retains the descriptors and must validate the owner and run directory
// before and after this helper. No workspace or launch authority is returned.
@(private)
validate_selected :: proc(dir, fd: i32, device: u64, uid: u32, checkpoint_revision: u64, checkpoint: Digest, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil, observe: Observer = nil, observe_ctx: rawptr = nil, transfer: Transfer = native_transfer) -> (header: rs.Header, summary: Summary, reason: Reason) {
 // The caller already pinned and checked this entry. Losing that binding is
 // ownership loss, including before the first read, and revokes its cursor.
 if !private_named_binding(dir, fd, "journal", .Image, device, uid) {return {}, {}, .Ownership_Lost}
 before, ok := fd_metadata(fd)
 if !ok {return {}, {}, .IO}
 h, s, read_reason := validate_stream_prefixes_checked(fd, before.size, checkpoint_revision, checkpoint, 0, nil, 0, nil, transfer, cancel, cancel_ctx, observe, observe_ctx)
 if read_reason != .None {return {}, {}, read_reason}
 if r := sync_selected(fd, dir); r != .None {return {}, {}, r}
 if !private_named_binding(dir, fd, "journal", .Image, device, uid) {return {}, {}, .Ownership_Lost}
 after, found := fd_metadata(fd)
 if !found || !same_inode(before, after) || before.size != after.size {return {}, {}, .Ownership_Lost}
 if r := recheck_stream(fd, after.size, checkpoint_revision, checkpoint, h, s, transfer, cancel, cancel_ctx, observe, observe_ctx); r != .None {return {}, {}, r}
 return h, s, .None
}

// Single-pass validation plus the reopen barrier, for append where the copy
// pass re-verifies the chain inline and prepare_pending revalidates the
// candidate after sync. The pinned descriptor, size and inode rechecks
// around the barrier retain the binding guarantees of validate_selected.
@(private)
validate_selected_once :: proc(dir, fd: i32, device: u64, uid: u32, cancel: Cancel_Check = nil, cancel_ctx: rawptr = nil) -> (header: rs.Header, summary: Summary, pin: Window_Pin, reason: Reason) {
 if !private_named_binding(dir, fd, "journal", .Image, device, uid) {return {}, {}, {}, .Ownership_Lost}
 before, ok := fd_metadata(fd)
 if !ok {return {}, {}, {}, .IO}
 pinned: Window_Pin
 h, s, read_reason := validate_stream_prefixes_checked(fd, before.size, 0, {}, 0, nil, 0, nil, native_transfer, cancel, cancel_ctx, pin_out = &pinned)
 if read_reason != .None {return {}, {}, {}, read_reason}
 if r := sync_selected(fd, dir); r != .None {return {}, {}, {}, r}
 if !private_named_binding(dir, fd, "journal", .Image, device, uid) {return {}, {}, {}, .Ownership_Lost}
 after, found := fd_metadata(fd)
 if !found || !same_inode(before, after) || before.size != after.size {return {}, {}, {}, .Ownership_Lost}
 return h, s, pinned, .None
}
