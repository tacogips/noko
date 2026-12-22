package runstore

import "core:sys/posix"

// Open a permanent lock without following a name or blocking on a special file.
// The returned descriptor is owned by the caller; this alone does not confer
// ownership. A competing exclusive creator gets one existing-file retry.
@(private)
open_lock_entry :: proc "contextless" (dir: i32, device: u64, uid: u32, create := true) -> (i32, bool, Reason) {
 if dir < 0 {return -1, false, .Invalid}
 for pass in 0..<2 {
  s: posix.stat_t
  found := false
  missing := false
  for attempt in 0..=16 {
   if posix.fstatat(posix.FD(dir), "owner.lock", &s, {.SYMLINK_NOFOLLOW}) == .OK {found = true; break}
   err := io_errno()^
   if err == 2 {missing = true; break}
   if err != 4 || attempt == 16 {return -1, false, .IO}
  }
  before: Metadata
  if found {
   meta, ok := stat_metadata(s)
   before = meta
   // ACL is checked against the opened inode by private_named_binding.
   if !ok || !private_metadata(meta, .Lock, device, uid, true) {return -1, false, .Policy}
  } else if !missing {return -1, false, .IO}
  if missing && !create {return -1, false, .Missing}
  flags: posix.O_Flags = {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}
  if missing {flags += {.CREAT, .EXCL}}
  fd := posix.openat(posix.FD(dir), "owner.lock", flags, transmute(posix.mode_t)u16(0o600))
  if fd < 0 {
   if missing && io_errno()^ == 17 && pass == 0 {continue}
   return -1, false, .IO
  }
  opened, ok := fd_metadata(i32(fd))
  if !ok || (found && !same_inode(before, opened)) || !private_named_binding(dir, i32(fd), "owner.lock", .Lock, device, uid) {
   posix.close(fd)
   return -1, false, .Policy
  }
  return i32(fd), missing, .None
 }
 return -1, false, .IO
}
