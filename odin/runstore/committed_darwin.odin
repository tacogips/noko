package runstore

import rs "../runstate"
import "core:sys/posix"

// Read a selected journal without taking the writer lock or issuing a sync.
// The borrowed root remains the caller's responsibility. final_check runs while
// all store descriptors are pinned, immediately before the journal name check.
committed :: proc(root: i32, id: u64, final_check: Cancel_Check = nil, ctx: rawptr = nil, observe: Observer = nil, observe_ctx: rawptr = nil, durable := false) -> (header: rs.Header, summary: Summary, status: Status) {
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
  if posix.fstatat(posix.FD(root), path, &entry, {.SYMLINK_NOFOLLOW}) == .OK {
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
 dir := posix.openat(posix.FD(root), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if dir < 0 {status.reason = checked_open_error(io_errno()^, true); return}
 defer posix.close(dir)
 opened, opened_ok := fd_metadata(i32(dir))
 if !opened_ok {status.reason = .IO; return}
 if !same_inode(before_name, opened) {status.reason = .Ownership_Lost; return}
 reason := named_binding_reason(root, i32(dir), path, .Directory, meta.device, uid)
 if reason != .None {status.reason = reason; return}
 fd, image_reason := open_selected_image(i32(dir), meta.device, uid)
 if image_reason != .None {status.reason = image_reason; return}
 defer posix.close(posix.FD(fd))
 before, found := fd_metadata(fd)
 if !found {status.reason = .IO; return}
 if durable {
  // Anchoring callers publish durable state that names this revision, so
  // the selected image and its directory entry must be durable first.
  status.phase = .Sync
  if r := sync_selected(fd, i32(dir)); r != .None {status.reason = r; return}
 }
 status.phase = .Validate
 h, s, read_reason := validate_stream_prefixes_checked(fd, before.size, 0, {}, 0, nil, 0, nil, native_transfer, nil, nil, observe, observe_ctx)
 if read_reason != .None {status.reason = read_reason; return}
 if h.identity.run_id != id {status.reason = .Identity_Mismatch; return}
 after, still_found := fd_metadata(fd)
 root_after, root_found := fd_metadata(root)
 if !still_found || !same_inode(before, after) || before.size != after.size || !root_found || !same_inode(meta, root_after) || !private_metadata(root_after, .Directory, meta.device, uid, fd_acl_private(root)) || !private_named_binding(root, i32(dir), path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
 if final_check != nil && !final_check(ctx) {status.reason = .Ownership_Lost; return}
 root_final, root_final_found := fd_metadata(root)
 if !root_final_found || !same_inode(meta, root_final) || !private_metadata(root_final, .Directory, meta.device, uid, fd_acl_private(root)) {status.reason = .Ownership_Lost; return}
 final_meta, final_found := fd_metadata(fd)
 if !final_found || !same_inode(before, final_meta) || final_meta.size != before.size || !private_named_binding(root, i32(dir), path, .Directory, meta.device, uid) {status.reason = .Ownership_Lost; return}
 if !private_named_binding_size(i32(dir), fd, "journal", .Image, meta.device, uid, before.size) {status.reason = .Ownership_Lost; return}
 header, summary = h, s
 status.revision = s.revision
 return
}
