package runstore

import "core:sys/posix"

// Snapshots are evidence for the separate privacy and binding checks, never
// authority by themselves. Negative sizes cannot represent a valid entry.
@(private)
stat_metadata :: proc "contextless" (s: posix.stat_t) -> (Metadata, bool) {
 if s.st_size < 0 {return {}, false}
 return Metadata{device = u64(u32(s.st_dev)), inode = u64(s.st_ino), links = u64(s.st_nlink), size = u64(s.st_size), uid = u32(s.st_uid), mode = u32(transmute(posix._mode_t)s.st_mode)}, true
}

@(private)
fd_metadata :: proc "contextless" (fd: i32) -> (Metadata, bool) {
 if fd < 0 {return {}, false}
 for attempt in 0..=16 {
  s: posix.stat_t
  if posix.fstat(posix.FD(fd), &s) == .OK {return stat_metadata(s)}
  if io_errno()^ != 4 || attempt == 16 {return {}, false}
 }
 return {}, false
}

// Caller supplies a single fixed, NUL-terminated name. Never follow symlinks.
@(private)
named_metadata :: proc "contextless" (dir: i32, name: cstring) -> (Metadata, bool) {
 if dir < 0 || name == nil {return {}, false}
 for attempt in 0..=16 {
  s: posix.stat_t
  if posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) == .OK {return stat_metadata(s)}
  if io_errno()^ != 4 || attempt == 16 {return {}, false}
 }
 return {}, false
}
