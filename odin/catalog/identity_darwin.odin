package catalog

import "core:sys/posix"

// These operations borrow the descriptor. The owner retains it until SQLite
// closes; closing the descriptor releases the advisory lock.
// Darwin <sys/file.h>, <sys/fcntl.h>, <stdio.h> and <sys/mount.h> values with no core:sys/posix name.
@(private) LOCK_SH :: i32(1)
@(private) LOCK_EX :: i32(2)
@(private) LOCK_NB :: i32(4)
@(private) F_GETPATH :: 50
@(private) RENAME_EXCL :: u32(4)
@(private) MNT_LOCAL :: u32(0x1000)
@(private) EINTR :: i32(posix.Errno.EINTR)

foreign import system "system:System"
foreign system {
 flock :: proc "c" (fd: i32, operation: i32) -> i32 ---
 fsync :: proc "c" (fd: i32) -> i32 ---
}

@(private)
lock_exclusive :: proc(fd: i32) -> Error {
 if fd < 0 { return .Invalid_Input }
 if flock(fd, LOCK_EX | LOCK_NB) != 0 { return .Busy }
 return .None
}

@(private)
durable_sync :: proc(fd: i32) -> Error {
 if fd < 0 { return .Invalid_Input }
 if fsync(fd) != 0 { return .Write_Failed }
 return .None
}

File_Identity :: struct { device, inode: u64 }

// Compare the descriptor to its no-follow directory entry every time it is used.
@(private)
validate_identity :: proc(parent, fd: i32, name: cstring, directory: bool) -> (File_Identity, bool) {
 if parent < 0 || fd < 0 || name == nil { return {}, false }
 n := string(name)
 if len(n) == 0 || n == "." || n == ".." { return {}, false }
 for c in n { if c == '/' { return {}, false } }
 a, b: posix.stat_t
 if posix.fstat(posix.FD(fd), &a) != {} || posix.fstatat(posix.FD(parent), name, &b, {.SYMLINK_NOFOLLOW}) != {} { return {}, false }
 if a.st_dev != b.st_dev || a.st_ino != b.st_ino || a.st_mode != b.st_mode || a.st_uid != posix.geteuid() || b.st_uid != a.st_uid { return {}, false }
 mode := transmute(u16)a.st_mode
 if directory {
  if !posix.S_ISDIR(a.st_mode) || mode & 0o7777 != 0o700 { return {}, false }
 } else {
  if !posix.S_ISREG(a.st_mode) || mode & 0o7777 != 0o600 || a.st_nlink != 1 || b.st_nlink != 1 { return {}, false }
 }
 return {u64(a.st_dev), u64(a.st_ino)}, true
}

// An owned candidate must remain open until SQLite has closed. Closing any
// descriptor for the database while SQLite holds POSIX locks can release them.
Candidate :: struct {
 fd: i32,
 identity: File_Identity,
 path: [4096]u8,
}

@(private)
valid_leaf :: proc(name: cstring) -> bool {
 if name == nil { return false }
 n := string(name)
 if len(n) == 0 || n == "." || n == ".." { return false }
 for c in n { if c == '/' { return false } }
 return true
}

// The caller owns the returned descriptor and holds it through SQLite close.
@(private)
open_candidate :: proc(parent: i32, name: cstring, create: bool) -> (Candidate, Error) {
 result := Candidate{fd = -1}
 if parent < 0 || !valid_leaf(name) { return result, .Invalid_Input }
 flags := posix.O_Flags{.RDWR, .NOFOLLOW, .CLOEXEC}
 if create { flags |= {.CREAT, .EXCL} }
 fd := i32(posix.openat(posix.FD(parent), name, flags, transmute(posix.mode_t)u16(0o600)))
 if fd < 0 { return result, .Invalid_Input }
 id, ok := validate_identity(parent, fd, name, false)
 if !ok { _ = posix.close(posix.FD(fd)); return result, .Invalid_Input }
 if create && (durable_sync(fd) != .None || durable_sync(parent) != .None) {
  _ = posix.close(posix.FD(fd)); return result, .Write_Failed
 }
 // Darwin F_GETPATH writes at most MAXPATHLEN bytes including the NUL.
 if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(F_GETPATH), rawptr(&result.path[0])) != 0 {
  _ = posix.close(posix.FD(fd)); return Candidate{fd = -1}, .Invalid_Input
 }
 result.fd = fd
 result.identity = id
 return result, .None
}

@(private)
acquire_writer :: proc(parent: i32, name: cstring) -> (i32, Error) {
 if parent < 0 || !valid_leaf(name) { return -1, .Invalid_Input }
 fd := i32(posix.openat(posix.FD(parent), name, {.RDWR, .NOFOLLOW, .CLOEXEC, .CREAT}, transmute(posix.mode_t)u16(0o600)))
 initial_errno: posix.Errno
 if fd < 0 { initial_errno = posix.errno() }
 return finish_writer_acquisition(parent, name, fd, initial_errno)
}

@(private)
finish_writer_acquisition :: proc(parent: i32, name: cstring, initial_fd: i32, initial_errno: posix.Errno) -> (i32, Error) {
 fd := initial_fd
 if fd < 0 {
  if initial_errno != .ENOENT { return -1, .Invalid_Input }
  // On Darwin a concurrent create-open can report ENOENT even when the
  // lock entry is visible to the next lookup. Join that entry if it exists.
  fd = i32(posix.openat(posix.FD(parent), name, {.RDWR, .NOFOLLOW, .CLOEXEC}, {}))
  if fd < 0 { return -1, .Invalid_Input }
 }
 _, ok := validate_identity(parent, fd, name, false)
 err := lock_exclusive(fd) if ok else Error.Invalid_Input
 if err == .None && (durable_sync(fd) != .None || durable_sync(parent) != .None) {
  err = .Write_Failed
 }
 if err != .None {
  if posix.close(posix.FD(fd)) != .OK { return -1, .Write_Failed }
  return -1, err
 }
 return fd, .None
}

@(private)
acquire_existing_writer :: proc(parent: i32, name: cstring) -> (i32, Error) {
 fd := i32(posix.openat(posix.FD(parent), name, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
 if fd < 0 { return -1, .Invalid_Input }
 _, valid := validate_identity(parent, fd, name, false)
 err := lock_exclusive(fd) if valid else Error.Invalid_Input
 if err == .None { return fd, .None }
 if posix.close(posix.FD(fd)) != .OK { return -1, .Write_Failed }
 return -1, err
}
