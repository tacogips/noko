package wrike

import "core:mem"
import "core:strings"
import "core:sys/posix"
import transport "../transport"

@(private)
part_name :: proc(part: string, buffer: ^[256]u8) -> cstring {
	buffer^ = {}
	if len(part) == 0 || len(part) > 255 || part == "." || part == ".." ||
	   strings.index_byte(part, 0) >= 0 {return nil}
	copy(buffer[:], part)
	return cstring(&buffer[0])
}

// Walk every component without following a link. For policy and token files,
// base is the already checked private app root. Absolute paths are used for
// explicit query inputs and an approved output path only.
open_parent :: proc(base: posix.FD, path: string, leaf: ^[256]u8, private_chain := false) -> posix.FD {
	if path == "" || len(path) > 1000 {return -1}
	dir: posix.FD
	start := 0
	if path[0] == '/' {
		if base >= 0 || !safe_path(path) {return -1}
		dir = posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		start = 1
	} else {
		if base < 0 {return -1}
		dir = posix.openat(base, ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	if dir < 0 {return -1}
	for at in start..=len(path) {
		if at < len(path) && path[at] != '/' {continue}
		name := part_name(path[start:at], leaf)
		if name == nil {posix.close(dir); return -1}
		if private_chain {
			if _, owned := owner_of(dir); !owned {posix.close(dir); return -1}
		}
		if at == len(path) {return dir}
		next := posix.openat(dir, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		closed := posix.close(dir)
		if next < 0 {return -1}
		if closed != .OK {posix.close(next); return -1}
		dir = next
		start = at + 1
	}
	posix.close(dir)
	return -1
}

// Caller owns the bytes in its arena. Sensitive callers wipe them before
// arena teardown. No prefix is ever returned on failure.
read_input :: proc(base: posix.FD, path: string, limit: int, private: bool,
                   allocator: mem.Allocator, identity: ^posix.stat_t = nil, private_chain := false) -> ([]u8, bool) {
	leaf: [256]u8
	dir := open_parent(base, path, &leaf, private_chain)
	if dir < 0 {return nil, false}
	dir_open := true
	defer if dir_open {posix.close(dir)}
	if private {
		if _, ok := owner_of(dir); !ok {return nil, false}
	}
	fd := posix.openat(dir, cstring(&leaf[0]), {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {return nil, false}
	open := true
	defer if open {posix.close(fd)}
	before, after, named: posix.stat_t
	if posix.fstat(fd, &before) != .OK || !posix.S_ISREG(before.st_mode) ||
	   before.st_uid != posix.geteuid() || before.st_nlink != 1 ||
	   before.st_size <= 0 || i64(before.st_size) > i64(limit) ||
	   private && (u32(transmute(posix._mode_t)before.st_mode) != 0o100600 || !no_acl(fd)) {return nil, false}
	bytes, err := make([]u8, int(before.st_size), allocator)
	if err != nil {return nil, false}
	complete := transport.read_exact(i32(fd), bytes) == .Ok && posix.fstat(fd, &after) == .OK &&
	            same_input(before, after)
	reopened := open_parent(base, path, &leaf, private_chain)
	if reopened < 0 {
		complete = false
	} else {
		first_parent, current_parent: posix.stat_t
		complete = complete && posix.fstat(dir, &first_parent) == .OK &&
		           posix.fstat(reopened, &current_parent) == .OK &&
		           first_parent.st_dev == current_parent.st_dev && first_parent.st_ino == current_parent.st_ino &&
		           posix.fstatat(reopened, cstring(&leaf[0]), &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		           same_input(after, named)
		if posix.close(reopened) != .OK {complete = false}
	}
	closed := posix.close(fd)
	open = false
	parent_closed := posix.close(dir)
	dir_open = false
	if !complete || closed != .OK || parent_closed != .OK {
		mem.zero_explicit(raw_data(bytes), len(bytes))
		delete(bytes, allocator)
		return nil, false
	}
	if identity != nil {identity^ = before}
	return bytes, true
}

@(private)
same_input :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
	       a.st_uid == b.st_uid && a.st_mode == b.st_mode && a.st_nlink == b.st_nlink &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}
