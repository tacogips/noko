#+build darwin
package sendcli

// Pinned private handles. Directories are walked from "/" one no-follow
// component at a time. Nothing outside the named host and the directories its
// owner enrolled is read.

import instruction "../instruction"
import "core:c"
import "core:sys/posix"

foreign import send_libc "system:c"

@(default_calling_convention = "c")
foreign send_libc {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	sys_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	sys_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	sys_flock :: proc(fd: i32, op: i32) -> i32 ---
}

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
EWOULDBLOCK :: 35

SLOTS :: 32

@(private)
Identity :: struct {
	device, inode: u64,
	mode, uid:     u32,
}

@(private)
identity_of :: proc(fd: i32) -> (m: Identity, ok: bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return {}, false}
	return Identity{u64(u32(st.st_dev)), u64(st.st_ino), u32(transmute(posix._mode_t)st.st_mode), u32(st.st_uid)}, true
}

@(private)
acl_private :: proc(fd: i32) -> bool {
	acl := sys_acl_get(fd, 0x100)
	if acl != nil {
		sys_acl_free(acl)
		return false
	}
	return sys_errno()^ == ENOENT
}

@(private)
open_dir :: proc(path: string) -> (fd: i32, ok: bool) {
	if !path_ok(path) {return -1, false}
	cur := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if cur < 0 {return -1, false}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {continue}
		part := path[start:i]
		start = i + 1
		name: [256]u8
		copy(name[:255], part)
		next_fd := i32(posix.openat(posix.FD(cur), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		posix.close(posix.FD(cur))
		if next_fd < 0 {return -1, false}
		cur = next_fd
	}
	return cur, true
}

// An owner only 0700 directory with no granting ACL.
@(private)
private_dir :: proc(fd: i32) -> (Identity, bool) {
	m, ok := identity_of(fd)
	if !ok || m.mode != 0o040700 || m.uid != u32(posix.geteuid()) || !acl_private(fd) {return {}, false}
	return m, true
}

// A scope directory must be owned by the caller and writable by nobody else.
@(private)
scope_dir :: proc(fd: i32) -> (Identity, bool) {
	m, ok := identity_of(fd)
	if !ok || m.mode & 0o170000 != 0o040000 || m.mode & 0o022 != 0 || m.uid != u32(posix.geteuid()) {return {}, false}
	return m, true
}

@(private)
Slot_Read :: enum u8 {
	Absent,
	Ok,
	Bad,
}

@(private)
slot_name :: proc(slot: int, buf: ^[16]u8) -> cstring {
	text := "grant-00.nks"
	copy(buf[:], text)
	buf[6] = u8('0' + slot / 10)
	buf[7] = u8('0' + slot % 10)
	buf[len(text)] = 0
	return cstring(&buf[0])
}

// Read one enrollment slot into caller storage. A slot must be a private
// regular file with one link.
@(private)
read_slot :: proc(host: i32, slot: int, out: []u8) -> (n: int, status: Slot_Read) {
	buf: [16]u8
	name := slot_name(slot, &buf)
	fd := i32(posix.openat(posix.FD(host), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return 0, sys_errno()^ == ENOENT ? Slot_Read.Absent : Slot_Read.Bad}
	defer posix.close(posix.FD(fd))
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return 0, .Bad}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode != 0o100600 || u64(st.st_nlink) != 1 || u32(st.st_uid) != u32(posix.geteuid()) || !acl_private(fd) {return 0, .Bad}
	if st.st_size <= 0 || int(st.st_size) > len(out) || int(st.st_size) > instruction.MAX_GRANT {return 0, .Bad}
	size := int(st.st_size)
	done := 0
	for done < size {
		remaining: int = size - done
		got := posix.read(posix.FD(fd), raw_data(out[done:]), c.size_t(uint(remaining)))
		if got < 0 && sys_errno()^ == EINTR {continue}
		if got <= 0 {return 0, .Bad}
		done += int(got)
	}
	return size, .Ok
}

@(private)
write_fd :: proc(fd: i32, data: string) -> bool {
	done := 0
	base := raw_data(data)
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), base[done:], c.size_t(uint(remaining)))
		if n < 0 && sys_errno()^ == EINTR {continue}
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}
