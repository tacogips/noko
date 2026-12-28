#+build darwin
package topicmemory

import "core:sys/posix"
import ts "../topics/store"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error") sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock") flock :: proc(fd, operation: i32) -> i32 ---
	@(private, link_name = "acl_get_fd_np") acl_get :: proc(fd, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free") acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private) ENOENT :: 2
@(private) EINTR :: 4
@(private) EEXIST :: 17
@(private) EWOULDBLOCK :: 35
// Caller owns the checked directory descriptor.
open_directory :: proc(path: string) -> (i32, Failure) {
	if !path_valid(path) {return -1, .Usage}
	fd := i32(posix.open("/", {.DIRECTORY, .CLOEXEC}))
	if fd < 0 {return -1, .IO}
	at := 1
	for i in 1..=len(path) {
		if i < len(path) && path[i] != '/' {continue}
		name: [MAX_PATH+1]u8
		copy(name[:], path[at:i])
		at = i + 1
		next := i32(posix.openat(posix.FD(fd), cstring(&name[0]), {.DIRECTORY, .CLOEXEC, .NOFOLLOW}))
		err := sys_errno()^
		if posix.close(posix.FD(fd)) != .OK {
			if next >= 0 {_ = posix.close(posix.FD(next))}
			return -1, .IO
		}
		if next < 0 {return -1, .Missing if err == ENOENT else .Unsafe}
		fd = next
	}
	if !ts.private_directory(fd) {
		_ = posix.close(posix.FD(fd))
		return -1, .Unsafe
	}
	return fd, .None
}

Directory_ID :: struct {device, inode: u64}

directory_id :: proc(fd: i32) -> (Directory_ID, bool) {
	stat: posix.stat_t
	if posix.fstat(posix.FD(fd), &stat) != .OK {return {}, false}
	return ident(&stat), true
}

@(private)
ident :: proc(st: ^posix.stat_t) -> Directory_ID {
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

directory_current :: proc(path: string, want: Directory_ID) -> bool {
	fd, f := open_directory(path)
	if f != .None {return false}
	id, ok := directory_id(fd)
	closed := posix.close(posix.FD(fd)) == .OK
	return ok && id == want && closed
}

// One fixed child supplied by a trusted adapter. Parent remains caller-owned.
open_child :: proc(parent: i32, name: cstring, create: bool) -> (i32, Failure) {
	fd := i32(posix.openat(posix.FD(parent), name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW}))
	if fd < 0 && sys_errno()^ == ENOENT && create {
		if posix.mkdirat(posix.FD(parent), name, transmute(posix.mode_t)u16(0o700)) != .OK && sys_errno()^ != EEXIST {
			return -1, .IO
		}
		fd = i32(posix.openat(posix.FD(parent), name, {.DIRECTORY, .CLOEXEC, .NOFOLLOW}))
	}
	if fd < 0 {return -1, .Missing if sys_errno()^ == ENOENT else .Unsafe}
	if !ts.private_directory(fd) {
		_ = posix.close(posix.FD(fd))
		return -1, .Unsafe
	}
	return fd, .None
}

@(private)
file_private :: proc(st: ^posix.stat_t, id: Directory_ID) -> bool {
	return st.st_size >= 0 && st.st_nlink == 1 && u32(st.st_uid) == u32(posix.geteuid()) &&
	       transmute(posix._mode_t)st.st_mode == 0o100600 && ident(st).device == id.device
}

@(private)
stat_same :: proc(a, b: ^posix.stat_t) -> bool {
	return ident(a) == ident(b) && a.st_size == b.st_size &&
	       a.st_mode == b.st_mode && a.st_uid == b.st_uid && a.st_nlink == b.st_nlink &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private)
named :: proc(dir: i32, name: cstring, info: ^posix.stat_t) -> Failure {
	if posix.fstatat(posix.FD(dir), name, info, {.SYMLINK_NOFOLLOW}) == .OK {return .None}
	return .Missing if sys_errno()^ == ENOENT else .IO
}

@(private)
no_acl :: proc(fd: i32) -> bool {
	acl := acl_get(fd, 0x100)
	if acl == nil {return sys_errno()^ == ENOENT}
	_ = acl_free(acl)
	return false
}

@(private)
file_open :: proc(dir: i32, name: cstring, id: Directory_ID, info: ^posix.stat_t) -> (i32, Failure) {
	if f := named(dir, name, info); f != .None {return -1, f}
	if !file_private(info, id) {return -1, .Unsafe}
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC}))
	if fd < 0 {return -1, .Unsafe}
	opened: posix.stat_t
	if posix.fstat(posix.FD(fd), &opened) != .OK || !stat_same(info, &opened) || !no_acl(fd) {
		_ = posix.close(posix.FD(fd))
		return -1, .Unsafe
	}
	return fd, .None
}

@(private)
io_chunk :: proc(fd: i32, data: []u8, writing: bool) -> int {
	for _ in 0..<64 {
		n := posix.write(posix.FD(fd), raw_data(data), uint(len(data))) if writing else
		     posix.read(posix.FD(fd), raw_data(data), uint(len(data)))
		if n >= 0 || sys_errno()^ != EINTR {return int(n)}
	}
	return -1
}

@(private)
transfer :: proc(fd: i32, data: []u8, writing: bool) -> bool {
	off := 0
	for off < len(data) {
		n := io_chunk(fd, data[off:], writing)
		if n <= 0 || n > len(data) - off {return false}
		off += n
	}
	return true
}

write_all :: proc(fd: i32, text: string) -> bool {
	return transfer(fd, transmute([]u8)text, true)
}

@(private)
sync_fd :: proc(fd: i32) -> bool {
	for _ in 0..<64 {
		if posix.fsync(posix.FD(fd)) == .OK {return true}
		if sys_errno()^ != EINTR {return false}
	}
	return false
}

@(private)
flush_file :: proc(fd: i32) -> bool {
	return sync_fd(fd) && posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0
}
