#+build darwin
package instances

import "core:crypto/sha2"
import "core:fmt"
import "core:mem"
import "core:sys/posix"
import x "../instanceexecution"

// Fixed, comparable pin. Includes the contents of a regular file.
Path_Stamp :: struct {
	root: Root_Pin,
	uid, mode: u32,
	links, size: u64,
	modified, changed: posix.timespec,
	digest: [32]u8,
}

@(private = "file")
path_stamp :: proc(st: posix.stat_t) -> Path_Stamp {
	return {
		root = {u64(u32(st.st_dev)), u64(st.st_ino)}, uid = u32(st.st_uid),
		mode = u32(transmute(posix._mode_t)st.st_mode), links = u64(st.st_nlink),
		size = u64(st.st_size), modified = st.st_mtim, changed = st.st_ctim,
	}
}

@(private = "file")
path_unchanged :: proc(parent, fd: posix.FD, name: cstring, before: Path_Stamp) -> bool {
	named, opened: posix.stat_t
	return posix.fstat(fd, &opened) == .OK && posix.fstatat(parent, name, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		path_stamp(opened) == before && path_stamp(named) == before
}

Local_Path :: enum u8 {Definition, Executable, Workspace, Private_Home}

@(private = "file")
path_mode_ok :: proc(st: Path_Stamp, kind: Local_Path, fd: i32) -> bool {
	if st.uid != u32(posix.geteuid()) || st.mode & 0o7022 != 0 || !acl_private(fd) {return false}
	switch kind {
	case .Definition:
		return st.mode & 0o170077 == 0o100000 && st.links == 1 && st.size > 0 && st.size <= MAX_DEFINITION
	case .Executable:
		return st.mode & 0o170100 == 0o100100 && st.size > 0
	case .Workspace:
		return st.mode & 0o170100 == 0o040100
	case .Private_Home:
		return st.mode == 0o040700
	}
	return false
}

// Definition returns allocator-owned bytes. Other paths return only the stamp.
capture_path :: proc(path: string, kind: Local_Path, allocator := context.allocator) -> (data: []u8, stamp: Path_Stamp, why: Error) {
	name: [256]u8
	parent, ok := open_parent(path, &name)
	if !ok {return nil, {}, .Unsafe}
	opened := posix.openat(posix.FD(parent), cstring(&name[0]), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if opened < 0 {
		_ = close_fd(parent)
		return nil, {}, .Unsafe
	}
	buffer, captured, problem := capture_open(posix.FD(parent), opened, cstring(&name[0]), kind, allocator)
	file_closed := posix.close(opened) == .OK
	parent_closed := close_fd(parent)
	if !file_closed || !parent_closed {
		delete(buffer, allocator)
		return nil, {}, .IO
	}
	return buffer, captured, problem
}

@(private = "file")
capture_open :: proc(parent, fd: posix.FD, name: cstring, kind: Local_Path, allocator: mem.Allocator) -> ([]u8, Path_Stamp, Error) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK || st.st_size < 0 {return nil, {}, .Unsafe}
	pin := path_stamp(st)
	if !path_mode_ok(pin, kind, i32(fd)) || !path_unchanged(parent, fd, name, pin) {return nil, {}, .Unsafe}
	if kind != .Definition && posix.faccessat(parent, name, {.X_OK}, {.EACCESS}) != .OK {return nil, {}, .Unsafe}
	data: []u8
	published := false
	defer if !published {delete(data, allocator)}
	digest: sha2.Context_256
	sha2.init_256(&digest)
	switch kind {
	case .Definition:
		err: mem.Allocator_Error
		data, err = make([]u8, int(pin.size), allocator)
		if err != nil {return nil, {}, .Resource}
		if !read_all(i32(fd), data) {return nil, {}, .IO}
		sha2.update(&digest, data)
	case .Executable:
		// Match the existing engine's executable size bound.
		if pin.size > 1 << 30 {return nil, {}, .Limit}
		block: [16 * 1024]u8
		left := pin.size
		for left > 0 {
			n := int(min(left, len(block)))
			if !read_all(i32(fd), block[:n]) {return nil, {}, .IO}
			sha2.update(&digest, block[:n])
			left -= u64(n)
		}
	case .Workspace, .Private_Home:
	}
	if !path_unchanged(parent, fd, name, pin) {return nil, {}, .Stale}
	if kind == .Definition || kind == .Executable {sha2.final(&digest, pin.digest[:])}
	published = true
	return data, pin, .None
}

read_selection_pinned :: proc(path, workflow: string, allocator := context.allocator) -> ([]u8, Binding, Path_Stamp, Error) {
	source, pin, why := capture_path(path, .Definition, allocator)
	if why != .None {return nil, {}, {}, why}
	binding, admitted := admit_source_bytes(source, workflow, allocator)
	if admitted != .None {
		mem.zero_explicit(raw_data(source), len(source))
		delete(source, allocator)
		return nil, {}, {}, admitted
	}
	return source, binding, pin, .None
}

// The caller owns the returned fd. A negative fd carries no ownership.
open_execution_dir :: proc(view: ^Key_View, session: u64) -> (i32, Error) {
	if !view.live || view.root_fd < 0 || session == 0 || session >= x.MAX_SESSION {return -1, .Stale}
	name: [32]u8
	fmt.bprintf(name[:], "run-%d", session)
	dir := i32(posix.openat(posix.FD(view.root_fd), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if dir < 0 {return -1, .Not_Found if posix.errno() == .ENOENT else .Unsafe}
	base, base_ok := fd_meta(view.root_fd)
	meta, ok := fd_meta(dir)
	if !base_ok || !ok || meta.device != base.device || meta.uid != u32(posix.geteuid()) ||
	   meta.mode != 0o040700 || !acl_private(dir) {
		_ = close_fd(dir)
		return -1, .Unsafe
	}
	return dir, .None
}

// Reopen and compare a previously observed private store path.
root_is :: proc(path: string, pin: Root_Pin) -> bool {
	if pin.inode == 0 {return false}
	fd, _, why := open_root(path)
	if why != .None {return false}
	meta, ok := fd_meta(fd)
	return close_fd(fd) && ok && pin == (Root_Pin{meta.device, meta.inode})
}
