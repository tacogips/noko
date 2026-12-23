package authlocal

// Private descriptor I/O of the credential store. Directories are walked from
// "/" with no-follow opens. The store directory is owner-only. Files are owned
// single-link regular files with no bit outside 0600. Nothing here repairs
// the access of an existing object.

import "core:c"
import "core:mem"
import "core:sys/posix"
import "core:time"

foreign import auth_libc "system:c"

@(default_calling_convention = "c")
foreign auth_libc {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	sys_flock :: proc(fd: i32, op: i32) -> i32 ---
}

@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EEXIST :: 17
@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
F_FULLFSYNC :: 51
@(private)
PATH_LIMIT :: 1000
@(private)
LOCK_POLLS :: 2000
@(private)
LOCK_WAIT :: 5 * time.Millisecond

@(private)
STORE_NAME :: "credentials.json"
@(private)
LOCK_NAME :: "store.lock"

@(private)
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
meta_of :: proc(st: ^posix.stat_t) -> Meta {
	return Meta {
		u64(u32(st.st_dev)),
		u64(st.st_ino),
		u64(st.st_nlink),
		u64(max(st.st_size, 0)),
		u32(st.st_uid),
		u32(transmute(posix._mode_t)st.st_mode),
	}
}

@(private)
fd_meta :: proc(fd: i32) -> (Meta, bool) {
	st: posix.stat_t
	if posix.fstat(posix.FD(fd), &st) != .OK {return {}, false}
	return meta_of(&st), true
}

@(private)
owner_only_dir :: proc(m: Meta) -> bool {
	return m.mode & 0o170000 == 0o040000 && m.mode & 0o7077 == 0 && m.uid == u32(posix.geteuid())
}

@(private)
private_file :: proc(m: Meta) -> bool {
	return m.mode & 0o170000 == 0o100000 && m.mode & 0o7777 & ~u32(0o600) == 0 && m.links == 1 && m.uid == u32(posix.geteuid())
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

// Absolute, bounded, not the filesystem root, with no ".." component.
@(private)
valid_root :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > PATH_LIMIT || path[0] != '/' {return false}
	named := false
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {
			if path[i] == 0 {return false}
			continue
		}
		part := path[start:i]
		start = i + 1
		if part == ".." || len(part) > 255 {return false}
		if part != "" && part != "." {named = true}
	}
	return named
}

@(private)
Dir_Status :: enum u8 {
	Ok,
	Missing,
	Unsafe,
}

// Open the store directory. With `create`, missing components are made 0700.
@(private)
open_root :: proc(path: string, create: bool) -> (fd: i32, meta: Meta, status: Dir_Status) {
	if !valid_root(path) {return -1, {}, .Unsafe}
	current := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if current < 0 {return -1, {}, .Unsafe}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {continue}
		part := path[start:i]
		start = i + 1
		if part == "" || part == "." {continue}
		name: [256]u8
		copy(name[:255], part)
		leaf := cstring(&name[0])
		next := i32(posix.openat(posix.FD(current), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		if next < 0 && sys_errno()^ == ENOENT {
			if !create {
				close_fd(current)
				return -1, {}, .Missing
			}
			made := posix.mkdirat(posix.FD(current), leaf, transmute(posix.mode_t)u16(0o700)) == .OK
			if made || sys_errno()^ == EEXIST {
				next = i32(posix.openat(posix.FD(current), leaf, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
			}
			// A new entry must survive a crash before anything is stored below it.
			if next >= 0 && made &&
			   (posix.fchmod(posix.FD(next), transmute(posix.mode_t)u16(0o700)) != .OK || posix.fsync(posix.FD(current)) != .OK) {
				close_fd(next)
				next = -1
			}
		}
		close_fd(current)
		if next < 0 {return -1, {}, .Unsafe}
		current = next
	}
	m, ok := fd_meta(current)
	if !ok || !owner_only_dir(m) {
		close_fd(current)
		return -1, {}, .Unsafe
	}
	return current, m, .Ok
}

// The path still names the pinned directory.
@(private)
same_root :: proc(path: string, pinned: Meta) -> bool {
	fd, m, status := open_root(path, false)
	if status != .Ok {return false}
	close_fd(fd)
	return m.device == pinned.device && m.inode == pinned.inode
}

// Read the whole store file into `allocator`. found=false means no such name.
@(private)
read_store :: proc(dir: i32, allocator: mem.Allocator) -> (data: []u8, found: bool, ok: bool) {
	// A concurrent atomic replacement can drop the link count of an opened file.
	for _ in 0 ..< 16 {
		fd := i32(posix.openat(posix.FD(dir), STORE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		if fd < 0 {return nil, false, sys_errno()^ == ENOENT}
		defer close_fd(fd)
		m, mok := fd_meta(fd)
		if !mok {return nil, true, false}
		if m.links == 0 {continue}
		if !private_file(m) || m.size > u64(FILE_LIMIT) {return nil, true, false}
		size := int(m.size)
		buffer, err := make([]u8, size + 1, allocator)
		if err != nil {return nil, true, false}
		done := 0
		for done < len(buffer) {
			remaining := len(buffer) - done
			n := posix.read(posix.FD(fd), raw_data(buffer[done:]), c.size_t(remaining))
			if n < 0 {
				if sys_errno()^ == EINTR {continue}
				return nil, true, false
			}
			if n == 0 {break}
			done += int(n)
		}
		if done != size {return nil, true, false}
		return buffer[:size], true, true
	}
	return nil, true, false
}

// The lock name still refers to the held descriptor.
@(private)
same_lock :: proc(dir: i32, pinned: Meta) -> bool {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), LOCK_NAME, &st, {.SYMLINK_NOFOLLOW}) != .OK {return false}
	m := meta_of(&st)
	return private_file(m) && m.inode == pinned.inode && m.device == pinned.device
}

// Take the exclusive writer lock. Contention is bounded.
@(private)
open_lock :: proc(dir: i32) -> (fd: i32, meta: Meta, ok: bool) {
	mode := transmute(posix.mode_t)u16(0o600)
	fd = i32(posix.openat(posix.FD(dir), LOCK_NAME, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, mode))
	if fd >= 0 {
		if posix.fchmod(posix.FD(fd), mode) != .OK {
			close_fd(fd)
			return -1, {}, false
		}
	} else {
		if sys_errno()^ != EEXIST {return -1, {}, false}
		fd = i32(posix.openat(posix.FD(dir), LOCK_NAME, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		if fd < 0 {return -1, {}, false}
	}
	m, mok := fd_meta(fd)
	if mok && private_file(m) {
		for _ in 0 ..< LOCK_POLLS {
			if sys_flock(fd, LOCK_EX | LOCK_NB) == 0 {
				if same_lock(dir, m) {return fd, m, true}
				break
			}
			if sys_errno()^ != EINTR {time.sleep(LOCK_WAIT)}
		}
	}
	close_fd(fd)
	return -1, {}, false
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		remaining := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(remaining))
		if n < 0 {
			if sys_errno()^ == EINTR {continue}
			return false
		}
		if n == 0 {return false}
		done += int(n)
	}
	return true
}

// Publish `data` through a private sibling and an atomic rename. A failure
// before the rename keeps the original. A failed directory sync after the
// rename is Uncertain.
@(private)
publish :: proc(path: string, dir: i32, root_meta: Meta, lock_meta: Meta, data: []u8, suffix: u64, fault: Fault) -> Error {
	name: [64]u8
	n := copy(name[:], ".credentials.")
	hex := "0123456789abcdef"
	for i in 0 ..< 16 {
		name[n] = hex[(suffix >> u64(60 - 4 * i)) & 15]
		n += 1
	}
	stage := cstring(&name[0])
	mode := transmute(posix.mode_t)u16(0o600)
	fd := i32(posix.openat(posix.FD(dir), stage, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, mode))
	if fd < 0 {return .Unavailable}
	defer close_fd(fd)
	renamed := false
	defer if !renamed {_ = posix.unlinkat(posix.FD(dir), stage, {})}
	if posix.fchmod(posix.FD(fd), mode) != .OK {return .Unavailable}
	if fault == .Write {
		_ = write_all(fd, data[:len(data) / 2])
		return .Unavailable
	}
	if !write_all(fd, data) {return .Unavailable}
	if fault == .File_Sync || posix.fsync(posix.FD(fd)) != .OK {return .Unavailable}
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_FULLFSYNC)) != 0 {return .Unavailable}
	if !same_root(path, root_meta) || !same_lock(dir, lock_meta) {return .Unavailable}
	if fault == .Rename || posix.renameat(posix.FD(dir), stage, posix.FD(dir), STORE_NAME) != .OK {return .Unavailable}
	renamed = true
	if fault == .Directory_Sync || posix.fsync(posix.FD(dir)) != .OK {return .Uncertain}
	return .None
}
