#+build darwin
package instances

// Safe access to one private store directory and the operator's definition
// file. Every path is walked component by component without following links.
// Writers hold an exclusive lock on the pinned directory descriptor and publish
// a complete image through an exclusive stage and an atomic rename. Reads
// create and repair nothing. The conventions follow odin/workboard/store.

import "core:c"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import "core:time"

foreign import instances_libc "system:c"

@(default_calling_convention = "c")
foreign instances_libc {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	sys_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	sys_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	sys_flock :: proc(fd: i32, op: i32) -> i32 ---
	@(private, link_name = "unlinkat")
	sys_unlinkat :: proc(fd: i32, name: cstring, flags: i32) -> i32 ---
}

IMAGE_NAME :: "instances.img"
MAX_IMAGE :: 64 * 1024 * 1024
MAX_DEFINITION :: 1024 * 1024
@(private)
MAX_ROWS :: 4096

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
EEXIST :: 17
@(private)
EWOULDBLOCK :: 35

// Test control of the real publication path. The next write fails at the nth
// boundary. Boundaries one to four leave the old image. Five and six report
// Indeterminate. Zero disables.
@(private)
publish_cut: int

@(private)
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
close_fd :: proc(fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

@(private)
fd_meta :: proc(fd: i32) -> (Meta, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK || st.st_size < 0 { return {}, false }
	return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true
}

// ENOENT is the only proof that no granting ACL exists.
@(private)
acl_private :: proc(fd: i32) -> bool {
	acl := sys_acl_get(fd, 0x100)
	if acl != nil {
		sys_acl_free(acl)
		return false
	}
	return sys_errno()^ == ENOENT
}

// Open the parent of an already syntax-checked absolute path without following
// any link, and copy the final component into name.
@(private)
open_parent :: proc(path: string, name: ^[256]u8) -> (fd: i32, ok: bool) {
	if !path_ok(path) { return -1, false }
	fd = i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 { return -1, false }
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' { continue }
		name^ = {}
		copy(name[:255], path[start:i])
		if i == len(path) { return fd, true }
		next := i32(posix.openat(posix.FD(fd), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		posix.close(posix.FD(fd))
		if next < 0 { return -1, false }
		fd = next
		start = i + 1
	}
	posix.close(posix.FD(fd))
	return -1, false
}

// The store root: a 0700 directory of the caller without a granting ACL.
@(private)
open_root :: proc(root: string) -> (fd: i32, device: u64, why: Error) {
	name: [256]u8
	parent, ok := open_parent(root, &name)
	if !ok { return -1, 0, .Unsafe }
	defer posix.close(posix.FD(parent))
	fd = i32(posix.openat(posix.FD(parent), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 { return -1, 0, .Unsafe }
	m, mok := fd_meta(fd)
	if !mok || m.mode != 0o040700 || m.uid != u32(posix.geteuid()) || !acl_private(fd) {
		posix.close(posix.FD(fd))
		return -1, 0, .Unsafe
	}
	return fd, m.device, .None
}

@(private)
read_all :: proc(fd: i32, dst: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(dst) {
		rest := dst[done:]
		n := posix.read(posix.FD(fd), raw_data(rest), c.size_t(len(rest)))
		if n < 0 {
			if sys_errno()^ != EINTR || interrupted >= 16 { return false }
			interrupted += 1
			continue
		}
		if n == 0 { return false }
		done += int(n)
	}
	return true
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(data) {
		rest := data[done:]
		n := posix.write(posix.FD(fd), raw_data(rest), c.size_t(len(rest)))
		if n < 0 {
			if sys_errno()^ != EINTR || interrupted >= 16 { return false }
			interrupted += 1
			continue
		}
		if n == 0 { return false }
		done += int(n)
	}
	return true
}

// Read the operator's owner-private definition. The path is never retained.
@(private)
read_definition :: proc(path: string, allocator: mem.Allocator) -> (data: []u8, why: Error) {
	name: [256]u8
	parent, ok := open_parent(path, &name)
	if !ok { return nil, .Unsafe }
	defer posix.close(posix.FD(parent))
	fd := i32(posix.openat(posix.FD(parent), cstring(&name[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 { return nil, .Invalid_Definition if sys_errno()^ == ENOENT else .Unsafe }
	defer posix.close(posix.FD(fd))
	m, mok := fd_meta(fd)
	// A regular single-link file of the caller with no group or other access.
	if !mok || m.mode & 0o170000 != 0o100000 || m.mode & 0o7077 != 0 || m.links != 1 || m.uid != u32(posix.geteuid()) || !acl_private(fd) {
		return nil, .Unsafe
	}
	if m.size == 0 || m.size > MAX_DEFINITION { return nil, .Invalid_Definition }
	buffer, err := make([]u8, int(m.size), allocator)
	if err != nil { return nil, .Resource }
	if !read_all(fd, buffer) {
		delete(buffer, allocator)
		return nil, .IO
	}
	return buffer, .None
}

when ODIN_TEST {
	@(private)
	Read_Close_Test :: struct {
		force_failure:       bool,
		attempts, successes: int,
	}

	@(private, thread_local)
	image_close_test: ^Read_Close_Test
	@(private, thread_local)
	image_after_open: proc()
}

// The committed image, or nil for a valid root without one.
@(private)
read_image :: proc(dir: i32, device: u64, allocator: mem.Allocator) -> (image: []u8, why: Error) {
	// A concurrent rename can unlink the file just opened, so retry briefly.
	for _ in 0 ..< 16 {
		fd := i32(posix.openat(posix.FD(dir), IMAGE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if fd < 0 {
			if sys_errno()^ == ENOENT { return nil, .None }
			return nil, .Unsafe
		}
		when ODIN_TEST {
			if after_open := image_after_open; after_open != nil {
				image_after_open = nil
				after_open()
			}
		}
		buffer, retry, earlier := read_image_attempt(fd, device, allocator)
		closed := close_fd(fd)
		when ODIN_TEST {
			if observed := image_close_test; observed != nil {
				observed.attempts += 1
				if closed { observed.successes += 1 }
				if observed.force_failure { closed = false }
			}
		}
		if earlier != .None { return nil, earlier }
		if !closed {
			if buffer != nil { delete(buffer, allocator) }
			return nil, .IO
		}
		if retry { continue }
		return buffer, .None
	}
	return nil, .Busy
}

// Inspect and read a borrowed descriptor. Only a complete buffer is returned.
@(private = "file")
read_image_attempt :: proc(fd: i32, device: u64, allocator: mem.Allocator) -> ([]u8, bool, Error) {
	m, ok := fd_meta(fd)
	if !ok || !acl_private(fd) || m.mode != 0o100600 || m.uid != u32(posix.geteuid()) || m.device != device || m.links > 1 {
		return nil, false, .Unsafe
	}
	if m.links == 0 { return nil, true, .None }
	if m.size == 0 || m.size > MAX_IMAGE { return nil, false, .Corrupt }
	buffer, err := make([]u8, int(m.size), allocator)
	if err != nil { return nil, false, .Resource }
	if !read_all(fd, buffer) {
		delete(buffer, allocator)
		return nil, false, .IO
	}
	return buffer, false, .None
}

// Take the writer lock on the directory, waiting a bounded time.
@(private)
lock_writer :: proc(dir: i32) -> Error {
	for attempt in 0 ..< 400 {
		if sys_flock(dir, 2 | 4) == 0 { return .None }
		e := sys_errno()^
		if e != EWOULDBLOCK && e != EINTR { return .IO }
		if attempt < 399 { time.sleep(5 * time.Millisecond) }
	}
	return .Busy
}

@(private)
fullsync :: proc(fd: i32) -> Error {
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0 { return .None }
	switch sys_errno()^ {
	case 45, 102, 22: return .Unsupported
	}
	return .IO
}

// Publish a complete image. A failure before the rename keeps the old image.
// A failure after it is Indeterminate. Abandoned stages are never read.
@(private)
publish :: proc(dir: i32, image: []u8) -> Error {
	steps := 0
	cut := publish_cut
	publish_cut = 0
	cut_here :: proc(steps: ^int, cut: int) -> bool {
		steps^ += 1
		return steps^ == cut
	}
	name: [64]u8
	fd: i32 = -1
	stamp := time.to_unix_nanoseconds(time.now())
	for attempt in 0 ..< 16 {
		name = {}
		_ = fmt.bprintf(name[:63], "instances.stage.%d.%d.%d", i32(posix.getpid()), stamp, attempt)
		fd = i32(posix.openat(posix.FD(dir), cstring(&name[0]), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 { break }
		if sys_errno()^ != EEXIST { return .IO }
	}
	if fd < 0 { return .Busy }
	defer posix.close(posix.FD(fd))
	// Only the stage this call created is ever removed.
	renamed := false
	defer if !renamed { _ = sys_unlinkat(dir, cstring(&name[0]), 0) }
	m, ok := fd_meta(fd)
	if !ok || m.mode != 0o100600 || m.links != 1 || !acl_private(fd) { return .Unsafe }
	if cut_here(&steps, cut) { return .IO }
	if !write_all(fd, image) { return .IO }
	if cut_here(&steps, cut) { return .IO }
	if posix.fsync(posix.FD(fd)) != .OK { return .IO }
	if why := fullsync(fd); why != .None { return why }
	if cut_here(&steps, cut) { return .IO }
	if cut_here(&steps, cut) { return .IO }
	if posix.renameat(posix.FD(dir), cstring(&name[0]), posix.FD(dir), IMAGE_NAME) != .OK { return .IO }
	renamed = true
	if cut_here(&steps, cut) { return .Indeterminate }
	if posix.fsync(posix.FD(dir)) != .OK { return .Indeterminate }
	if cut_here(&steps, cut) { return .Indeterminate }
	if fullsync(fd) != .None { return .Indeterminate }
	return .None
}
