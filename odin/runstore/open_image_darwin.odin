package runstore

import "core:sys/posix"

// Pin the selected image without following special entries. The reservation's
// directory and owner bindings must also be checked by the caller before use.
// An absent journal inside a reservation is an interrupted creation, not a
// vacant run ID. The returned descriptor belongs to the caller.
@(private)
open_selected_image :: proc "contextless" (dir: i32, device: u64, uid: u32) -> (fd: i32, reason: Reason) {
 if dir < 0 {return -1, .Invalid}
 before: Metadata
 found := false
 for attempt in 0..=16 {
  s: posix.stat_t
  if posix.fstatat(posix.FD(dir), "journal", &s, {.SYMLINK_NOFOLLOW}) == .OK {
   before, found = stat_metadata(s)
   if !found {return -1, .Policy}
   break
  }
  err := io_errno()^
  if err == 2 {return -1, .Incomplete}
  if err != 4 || attempt == 16 {return -1, .IO}
 }
 if !found {return -1, .IO}
 if !private_metadata(before, .Image, device, uid, true) {return -1, .Policy}
 selected := posix.openat(posix.FD(dir), "journal", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if selected < 0 {return -1, checked_open_error(io_errno()^, false)}
 opened, ok := fd_metadata(i32(selected))
 if !ok || !same_inode(before, opened) || !private_named_binding(dir, i32(selected), "journal", .Image, device, uid) {
  posix.close(selected)
  return -1, .Ownership_Lost
 }
 return i32(selected), .None
}
