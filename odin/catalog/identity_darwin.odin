package catalog

// These operations borrow the descriptor. The owner retains it until SQLite
// closes; closing the descriptor releases the advisory lock.
foreign import system "system:System"
foreign system {
 flock :: proc "c" (fd: i32, operation: i32) -> i32 ---
 fsync :: proc "c" (fd: i32) -> i32 ---
}

@(private)
lock_exclusive :: proc(fd: i32) -> Error {
 if fd < 0 { return .Invalid_Input }
 if flock(fd, 2 | 4) != 0 { return .Busy }
 return .None
}

@(private)
durable_sync :: proc(fd: i32) -> Error {
 if fd < 0 { return .Invalid_Input }
 if fsync(fd) != 0 { return .Write_Failed }
 return .None
}

import "core:sys/posix"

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
 // Darwin O_RDWR, O_NOFOLLOW, O_CLOEXEC, and optionally O_CREAT|O_EXCL.
 flags: i32 = 0x0002 | 0x0100 | 0x1000000
 if create { flags |= 0x0200 | 0x0800 }
 fd := i32(posix.openat(posix.FD(parent), name, transmute(posix.O_Flags)flags, transmute(posix.mode_t)u16(0o600)))
 if fd < 0 { return result, .Invalid_Input }
 id, ok := validate_identity(parent, fd, name, false)
 if !ok { _ = posix.close(posix.FD(fd)); return result, .Invalid_Input }
 if create && (durable_sync(fd) != .None || durable_sync(parent) != .None) {
  _ = posix.close(posix.FD(fd)); return result, .Write_Failed
 }
 // Darwin F_GETPATH writes at most MAXPATHLEN bytes including the NUL.
 if posix.fcntl(posix.FD(fd), posix.FCNTL_Cmd(50), rawptr(&result.path[0])) != 0 {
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
 if fd < 0 { return -1, .Invalid_Input }
 _, ok := validate_identity(parent, fd, name, false)
 if !ok { _ = posix.close(posix.FD(fd)); return -1, .Invalid_Input }
 e := lock_exclusive(fd)
 if e != .None { _ = posix.close(posix.FD(fd)); return -1, e }
 if durable_sync(fd) != .None || durable_sync(parent) != .None {
  _ = posix.close(posix.FD(fd)); return -1, .Write_Failed
 }
 return fd, .None
}
