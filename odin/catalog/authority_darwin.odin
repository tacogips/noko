package catalog

import "core:sys/posix"
import "core:c"

// The record is bounded and contains no pointers into the input buffer.
Authority_Record :: struct {
 project, store: [256]u8,
 project_len, store_len: u16,
 identity: File_Identity,
 authority: [16]u8,
 role: Copy_Role,
 uid: u64,
}
Copy_Role :: enum u8 {Project, User}
LOCAL_COPY_PRINCIPAL :: "local"
USER_AUTHORITY_SUFFIX :: 14
AUTHORITY_MAX :: 1 + 2 + 2 + 256 + 256 + 16 + 16 + USER_AUTHORITY_SUFFIX

@(private)
canonical_user_authority :: proc(r: Authority_Record) -> bool {
 if r.project_len != 16 || r.store_len != 16 || r.identity.device == 0 ||
    r.identity.inode == 0 || r.authority == ([16]u8{}) || r.uid != u64(posix.geteuid()) { return false }
 value := r
 keys := [2][256]u8{value.project, value.store}
 for &key in keys {
  device, inode: u64
  for i in 0..<8 {
   device = (device << 8) | u64(key[i])
   inode = (inode << 8) | u64(key[i+8])
  }
  if device == 0 || inode == 0 { return false }
  for b in key[16:] { if b != 0 { return false } }
 }
 return true
}

@(private)
encode_authority :: proc(r: Authority_Record, out: []u8) -> (int, bool) {
 value := r
 p, s := int(value.project_len), int(value.store_len)
 if p == 0 || s == 0 || p > 256 || s > 256 { return 0, false }
 n := 5 + p + s + 32
 if r.role == .User {
  if !canonical_user_authority(r) { return 0, false }
  n += USER_AUTHORITY_SUFFIX
 } else if r.role != .Project || r.uid != 0 { return 0, false }
 if len(out) < n { return 0, false }
 out[0] = 2 if r.role == .User else 1
 out[1] = u8(p >> 8); out[2] = u8(p & 255)
 out[3] = u8(s >> 8); out[4] = u8(s & 255)
 copy(out[5:5+p], value.project[:p]); copy(out[5+p:5+p+s], value.store[:s])
 off := 5+p+s
 for i in 0..<8 { out[off+i] = u8((r.identity.device >> uint(56-8*i)) & 255); out[off+8+i] = u8((r.identity.inode >> uint(56-8*i)) & 255) }
 copy(out[off+16:off+32], value.authority[:])
 if r.role == .User {
  suffix := off+32
  out[suffix] = u8(Copy_Role.User)
  for i in 0..<8 { out[suffix+1+i] = u8((r.uid >> uint(56-8*i)) & 255) }
  copy(out[suffix+9:n], LOCAL_COPY_PRINCIPAL)
 }
 return n, true
}

@(private)
decode_authority :: proc(data: []u8) -> (Authority_Record, bool) {
 r: Authority_Record
 if len(data) < 5 || (data[0] != 1 && data[0] != 2) { return r, false }
 p := int(data[1])*256 + int(data[2]); s := int(data[3])*256 + int(data[4])
 suffix := USER_AUTHORITY_SUFFIX if data[0] == 2 else 0
 if p == 0 || s == 0 || p > 256 || s > 256 || len(data) != 5+p+s+32+suffix { return r, false }
 r.project_len = u16(p); r.store_len = u16(s)
 copy(r.project[:], data[5:5+p]); copy(r.store[:], data[5+p:5+p+s])
 off := 5+p+s
 for i in 0..<8 { r.identity.device = (r.identity.device << 8) | u64(data[off+i]); r.identity.inode = (r.identity.inode << 8) | u64(data[off+8+i]) }
 copy(r.authority[:], data[off+16:off+32])
 if suffix != 0 {
  start := off+32
  if data[start] != u8(Copy_Role.User) || string(data[start+9:]) != LOCAL_COPY_PRINCIPAL { return {}, false }
  r.role = .User
  for i in 0..<8 { r.uid = (r.uid << 8) | u64(data[start+1+i]) }
  if !canonical_user_authority(r) { return {}, false }
 }
 return r, true
}

// Read at most one byte beyond the maximum, rejecting both truncation and trailing data.
@(private)
read_authority :: proc(parent: i32, name: cstring) -> (Authority_Record, Error) {
 record, _, err := read_authority_identity(parent, name)
 return record, err
}

@(private)
read_authority_identity :: proc(parent: i32, name: cstring) -> (Authority_Record, File_Identity, Error) {
 if parent < 0 || !valid_leaf(name) { return {}, {}, .Invalid_Input }
 fd := posix.openat(posix.FD(parent), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {})
 for i32(fd) < 0 && posix.errno() == .EINTR {
  fd = posix.openat(posix.FD(parent), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {})
 }
 if i32(fd) < 0 { return {}, {}, .Invalid_Input }
 record, identity, err := read_authority_fd(parent, name, fd)
 if posix.close(fd) != .OK { return {}, {}, .Write_Failed }
 return record, identity, err
}

@(private)
read_authority_fd :: proc(parent: i32, name: cstring, fd: posix.FD) -> (Authority_Record, File_Identity, Error) {
 identity, ok := validate_identity(parent, i32(fd), name, false)
 if !ok { return {}, {}, .Invalid_Input }
 buf: [AUTHORITY_MAX+1]u8
 used := 0
 for used < len(buf) {
  n := posix.read(fd, raw_data(buf[used:]), c.size_t(len(buf)-used))
  if n < 0 && posix.errno() == .EINTR { continue }
  if n < 0 { return {}, {}, .Invalid_Input }
  if n == 0 { break }
  used += int(n)
 }
 after, still_ok := validate_identity(parent, i32(fd), name, false)
 r, valid := decode_authority(buf[:used])
 if !still_ok || after != identity || !valid { return {}, {}, .Corrupt }
 return r, identity, .None
}

foreign import authority_system "system:System"
foreign authority_system {
 arc4random_buf :: proc "c" (buf: rawptr, size: c.size_t) ---
 renameatx_np :: proc "c" (from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
 unlinkat :: proc "c" (fd: i32, name: cstring, flags: i32) -> i32 ---
}

// parent is the independently verified private configuration directory.
@(private)
publish_authority :: proc(parent: i32, name: cstring, input: Authority_Record) -> (Authority_Record, Error) {
 if parent < 0 || !valid_leaf(name) { return {}, .Invalid_Input }
 r := input
 arc4random_buf(&r.authority[0], 16)
 buf: [AUTHORITY_MAX]u8
 n, valid := encode_authority(r, buf[:])
 if !valid { return {}, .Invalid_Input }
 random: [16]u8
 arc4random_buf(&random[0], 16)
 hex := "0123456789abcdef"
 temp: [44]u8
 copy(temp[:], transmute([]u8)string(".authority-"))
 for b, i in random { temp[11+i*2] = hex[int(b >> 4)]; temp[12+i*2] = hex[int(b & 15)] }
 // Include the complete random suffix and its terminating NUL.
 temp_name: [44]u8
 copy(temp_name[:], temp[:])
 fd := i32(posix.openat(posix.FD(parent), cstring(&temp_name[0]), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
 if fd < 0 { return {}, .Write_Failed }
 closed := false
 defer if !closed { _ = posix.close(posix.FD(fd)) }
 defer _ = unlinkat(parent, cstring(&temp_name[0]), 0)
 if durability_fault("reservation-write-v1") { return {}, .Write_Failed }
 used := 0
 for used < n {
  written := posix.write(posix.FD(fd), raw_data(buf[used:n]), c.size_t(n-used))
  if written < 0 && posix.errno() == .EINTR { continue }
  if written <= 0 { return {}, .Write_Failed }
  used += int(written)
 }
 if durability_fault("reservation-sync-v1") || durable_sync(fd) != .None { return {}, .Write_Failed }
 closed = true
 if posix.close(posix.FD(fd)) != .OK { return {}, .Write_Failed }
 // RENAME_EXCL prevents replacing a prior reservation, even on retries.
 if renameatx_np(parent, cstring(&temp_name[0]), parent, name, RENAME_EXCL) != 0 { return {}, .Write_Failed }
 if durable_sync(parent) != .None { return {}, .Write_Failed }
 return r, .None
}
