package runstore

import "core:sys/posix"

// Pin an existing reservation without following its name. The caller owns the
// returned descriptor and must revalidate it at each publication barrier.
@(private)
open_run_directory :: proc(owner: ^Owner, token, id: u64) -> (fd: i32, status: Status) {
 fd = -1
 status.phase = .Read
 name, ok := run_name(id)
 if !ok {status.reason = .Invalid; return}
 if reason := validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 raw: [17]u8
 copy(raw[:16], name[:])
 path := cstring(&raw[0])
 before: Metadata
 found := false
 for attempt in 0..=16 {
  s: posix.stat_t
  if posix.fstatat(posix.FD(owner.root_fd), path, &s, {.SYMLINK_NOFOLLOW}) == .OK {
   before, found = stat_metadata(s)
   if !found {status.reason = .Policy; return}
   break
  }
  err := io_errno()^
  if err == 2 {status.reason = .Missing; return}
  if err != 4 || attempt == 16 {status.reason = .IO; return}
 }
 if !found {status.reason = .IO; return}
 if !private_metadata(before, .Directory, owner.root_device, owner.root_uid, true) {status.reason = .Policy; return}
 dir := posix.openat(posix.FD(owner.root_fd), path, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
 if dir < 0 {
  status.reason = checked_open_error(io_errno()^, true)
  if status.reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  return
 }
 keep := false
 defer if !keep {posix.close(dir)}
 opened, valid := fd_metadata(i32(dir))
 // An unavailable descriptor snapshot is an I/O failure, not evidence that
 // the pinned name changed. Keep the owner usable for a later retry.
 if !valid {status.reason = .IO; return}
 if !same_inode(before, opened) {
  owner.poisoned = true
  invalidate_cursor(owner)
  status.reason = .Ownership_Lost; return
 }
 if binding_reason := named_binding_reason(owner.root_fd, i32(dir), path, .Directory, owner.root_device, owner.root_uid); binding_reason != .None {
  // A pre-existing ACL/mode/case violation or a transient descriptor
  // failure rejects this open without revoking a live owner.
  if binding_reason == .Ownership_Lost {owner.poisoned = true; invalidate_cursor(owner)}
  status.reason = binding_reason; return
 }
 if reason := validate_owner_binding(owner, token); reason != .None {status.reason = reason; return}
 fd = i32(dir)
 keep = true
 return
}
