package runstore

import "core:sys/posix"

// The caller holds and revalidates the owner and run-directory bindings. A
// staging entry is disposable only after the selected image has passed the
// reopen barrier; it is never used as a recovery source.
@(private)
cleanup_pending :: proc(dir, selected: i32, device: u64, uid: u32, owner: ^Owner = nil, token: u64 = 0, run_id: u64 = 0) -> Reason {
 _, _, selected_reason := validate_selected(dir, selected, device, uid, 0, {})
 if selected_reason != .None {return selected_reason}
 before: Metadata
 found := false
 for attempt in 0..=16 {
  s: posix.stat_t
  if posix.fstatat(posix.FD(dir), "pending", &s, {.SYMLINK_NOFOLLOW}) == .OK {
   before, found = stat_metadata(s)
   if !found {return .Policy}
   break
  }
  err := io_errno()^
  if err == 2 {return .None}
  if err != 4 || attempt == 16 {return .IO}
 }
 if !found {return .IO}
 if !private_metadata(before, .Image, device, uid, true) {return .Policy}
 fd := posix.openat(posix.FD(dir), "pending", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if fd < 0 {return checked_open_error(io_errno()^, false)}
 defer posix.close(fd)
 opened, ok := fd_metadata(i32(fd))
 if !ok || !same_inode(before, opened) || !private_named_binding(dir, i32(fd), "pending", .Image, device, uid) {return .Ownership_Lost}
 if owner != nil {
  if reason := validate_owner_binding(owner, token); reason != .None {return reason}
  name, valid := run_name(run_id)
  if !valid {return .Invalid}
  raw: [17]u8
  copy(raw[:16], name[:])
  if !private_named_binding(owner.root_fd, dir, cstring(&raw[0]), .Directory, device, uid) ||
     !private_named_binding(dir, selected, "journal", .Image, device, uid) ||
     !private_named_binding(dir, i32(fd), "pending", .Image, device, uid) {return .Ownership_Lost}
 }
 // The namespace is required to exclude uncooperative same-uid renamers.
 if posix.unlinkat(posix.FD(dir), "pending", {}) != .OK {return .IO}
 return .None
}
