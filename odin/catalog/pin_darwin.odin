package catalog

import "core:sys/posix"

// The NUL terminated fence leaf of one workflow ordinal.
@(private)
pin_name :: proc(ordinal: i64) -> (name: [5]u8) {
 n := ordinal
 for i in 0..<4 { name[3-i] = u8(n % 10) + '0'; n /= 10 }
 return
}

// The caller holds the writer lock and supplies the trusted pin directory identity.
// The returned descriptor owns the fence until closed.
@(private)
acquire_pin :: proc(parent: i32, directory: File_Identity, ordinal: i64, exclusive: bool) -> (i32, Error) {
 if parent < 0 || ordinal < 1 || ordinal > MAX_IDS { return -1, .Invalid_Input }
 st: posix.stat_t
 if posix.fstat(posix.FD(parent), &st) != {} || !posix.S_ISDIR(st.st_mode) ||
    u64(st.st_dev) != directory.device || u64(st.st_ino) != directory.inode ||
    st.st_uid != posix.geteuid() || transmute(u16)st.st_mode & 0o7777 != 0o700 { return -1, .Corrupt }
 name := pin_name(ordinal)
 leaf := cstring(&name[0])
 flags := posix.O_Flags{.RDWR, .NOFOLLOW, .CLOEXEC}
 fd := i32(posix.openat(posix.FD(parent), leaf, flags, transmute(posix.mode_t)u16(0o600)))
 if fd < 0 {
  fd = i32(posix.openat(posix.FD(parent), leaf, flags | {.CREAT, .EXCL}, transmute(posix.mode_t)u16(0o600)))
 }
 if fd < 0 { return -1, .Invalid_Input }
 _, ok := validate_identity(parent, fd, leaf, false)
 if !ok { _ = posix.close(posix.FD(fd)); return -1, .Corrupt }
 operation := LOCK_SH | LOCK_NB
 if exclusive { operation = LOCK_EX | LOCK_NB }
 if flock(fd, operation) != 0 { _ = posix.close(posix.FD(fd)); return -1, .In_Use }
 _, ok = validate_identity(parent, fd, leaf, false)
 if !ok { _ = posix.close(posix.FD(fd)); return -1, .Corrupt }
 return fd, .None
}
