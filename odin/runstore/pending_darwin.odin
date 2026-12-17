package runstore

import "core:sys/posix"

// Create only a new staging inode. An existing name is never opened or
// removed here: recovery must first validate the selected image and the
// abandoned entry. The caller must revalidate ownership and directory binding.
@(private)
create_pending :: proc "contextless" (dir: i32, device: u64, uid: u32) -> (i32, Reason) {
 if dir < 0 {return -1, .Invalid}
 fd := posix.openat(posix.FD(dir), "pending", {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
 if fd < 0 {
  if io_errno()^ == 17 {return -1, .Policy}
  return -1, .IO
 }
 if !private_named_binding(dir, i32(fd), "pending", .Image, device, uid) {
  posix.close(fd)
  return -1, .Policy
 }
 meta, ok := fd_metadata(i32(fd))
 if !ok || meta.size != 0 {
  posix.close(fd)
  return -1, .Policy
 }
 return i32(fd), .None
}

// Reopening a previously verified candidate must distinguish a vanished or
// symlink-substituted name from transient I/O. The former loses the binding.
@(private)
reopen_pending :: proc(dir: i32) -> (i32, Reason) {
 fd := posix.openat(posix.FD(dir), "pending", {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if fd < 0 {
  err := io_errno()^
  if err == 2 || err == 62 {return -1, .Ownership_Lost} // ENOENT, Darwin ELOOP
  return -1, .IO
 }
 return i32(fd), .None
}
