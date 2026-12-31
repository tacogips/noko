package resend_storage

import "core:crypto/hash"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "../../transport"
import "../spec"

Identity :: struct {
	device, inode: u64,
}
File :: struct {
	bytes: []u8,
	parent, identity: Identity,
	digest: [32]u8,
}

private_mode :: proc(s: ^posix.stat_t, mode: u16) -> bool {
	return s.st_uid == posix.geteuid() && (transmute(u16)s.st_mode & 0o7777) == mode
}

identity :: proc(s: ^posix.stat_t) -> Identity {return {u64(s.st_dev), u64(s.st_ino)}}

private_dir :: proc(fd: posix.FD) -> (Identity, bool) {
	s: posix.stat_t
	if posix.fstat(fd, &s) != .OK || !posix.S_ISDIR(s.st_mode) || !private_mode(&s, 0o700) || !no_acl(fd) {return {}, false}
	return identity(&s), true
}

// Opens each component relative to the previous descriptor without following
// links. The final directory and files in it must have owner-only modes.
parent_open :: proc(path: string, leaf: ^[256]u8) -> posix.FD {
	if !spec.file_path(path) {return -1}
	fd := posix.open("/", {.DIRECTORY, .CLOEXEC})
	if fd < 0 {return -1}
	rest := path[1:]
	for {
		name, tail, more := spec.split_once(rest, '/')
		z: [256]u8
		copy(z[:], name)
		if !more {
			if _, ok := private_dir(fd); !ok {posix.close(fd); return -1}
			leaf^ = z
			return fd
		}
		next := posix.openat(fd, cstring(&z[0]), {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
		closed := posix.close(fd) == .OK
		if !closed || next < 0 {
			if next >= 0 {posix.close(next)}
			return -1
		}
		fd, rest = next, tail
	}
}

same_parent :: proc(path: string, want: Identity) -> bool {
	leaf: [256]u8
	fd := parent_open(path, &leaf)
	if fd < 0 {return false}
	got, ok := private_dir(fd)
	return posix.close(fd) == .OK && ok && got == want
}

// The caller owns result.bytes on success. Bound before allocating, read the
// whole file, then compare the open and named file identities before return.
read_file :: proc(path: string, limit: int, within: string = "") -> (File, bool) {
	if within != "" && !(strings.has_prefix(path, within) && len(path) > len(within) && path[len(within)] == '/') {
		return {}, false
	}
	leaf: [256]u8
	dir := parent_open(path, &leaf)
	if dir < 0 {return {}, false}
	parent, valid := private_dir(dir)
	if !valid {posix.close(dir); return {}, false}
	fd := posix.openat(dir, cstring(&leaf[0]), {.NOFOLLOW, .NONBLOCK, .CLOEXEC})
	if fd < 0 {posix.close(dir); return {}, false}
	file, ok := read_fd(fd, limit)
	named: posix.stat_t
	still_named := posix.fstatat(dir, cstring(&leaf[0]), &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		identity(&named) == file.identity
	closed_file := posix.close(fd) == .OK
	closed_dir := posix.close(dir) == .OK
	if !ok || !still_named || !closed_file || !closed_dir || !same_parent(path, parent) {
		file_destroy(&file)
		return {}, false
	}
	file.parent = parent
	return file, true
}

@(private)
read_fd :: proc(fd: posix.FD, limit: int) -> (File, bool) {
	initial, after: posix.stat_t
	if posix.fstat(fd, &initial) != .OK || !posix.S_ISREG(initial.st_mode) || !private_mode(&initial, 0o600) ||
				initial.st_nlink != 1 || !no_acl(fd) || initial.st_size < 0 || i64(initial.st_size) > i64(limit) {return {}, false}
	bytes, err := make([]u8, int(initial.st_size))
	if err != nil {return {}, false}
	keep := false
	defer if !keep {wipe(bytes)}
	used := 0
	for used < len(bytes) {
		n := posix.read(fd, raw_data(bytes[used:]), uint(len(bytes)) - uint(used))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return {}, false}
		used += n
	}
	extra: u8
	for {
		n := posix.read(fd, &extra, 1)
		if n < 0 && posix.errno() == .EINTR {continue}
		if n != 0 {return {}, false}
		break
	}
	if posix.fstat(fd, &after) != .OK || identity(&initial) != identity(&after) ||
				initial.st_size != after.st_size || initial.st_mtim != after.st_mtim ||
				initial.st_ctim != after.st_ctim || !private_mode(&after, 0o600) || after.st_nlink != 1 {
		return {}, false
	}
	file := File{bytes = bytes, identity = identity(&after)}
	hash.hash_bytes_to_buffer(.SHA256, bytes, file.digest[:])
	keep = true
	return file, true
}

file_destroy :: proc(file: ^File) {
	wipe(file.bytes)
	file^ = {}
}

@(private)
wipe :: proc(bytes: []u8) {
	if len(bytes) != 0 {mem.zero_explicit(raw_data(bytes), len(bytes))}
	delete(bytes)
}

output_ready :: proc(path: string) -> (Identity, bool) {
	leaf: [256]u8
	dir := parent_open(path, &leaf)
	if dir < 0 {return {}, false}
	id, ok := private_dir(dir)
	st: posix.stat_t
	missing := posix.fstatat(dir, cstring(&leaf[0]), &st, {.SYMLINK_NOFOLLOW}) != .OK && posix.errno() == .ENOENT
	return id, posix.close(dir) == .OK && ok && missing
}

@(private)
Save_Guard :: struct {
	path: string,
	parent: Identity,
	live: transport.Live_Admission,
}

@(private)
save_check :: proc(ctx: rawptr, fd: i32) -> bool {
	guard := (^Save_Guard)(ctx)
	actual, ok := private_dir(posix.FD(fd))
	return ok && actual == guard.parent && same_parent(guard.path, guard.parent) &&
		guard.live.allowed != nil && guard.live.allowed(guard.live.ctx)
}

// Returned callback borrows guard until the synchronous signed request ends.
Destination :: Save_Guard

destination :: proc(guard: ^Destination, path: string, parent: Identity, live: transport.Live_Admission) -> transport.Save_Admission {
	guard^ = {path, parent, live}
	return {ctx = guard, allowed = save_check}
}

private_child :: proc(parent: posix.FD, name: cstring) -> (Identity, bool) {
	fd := posix.openat(parent, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {return {}, false}
	id, ok := private_dir(fd)
	return id, posix.close(fd) == .OK && ok
}

foreign import file_acl "system:c"

@(default_calling_convention = "c")
foreign file_acl {
	@(private, link_name = "acl_get_fd_np") read_acl :: proc(fd: posix.FD, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free") release_acl :: proc(rawptr) -> i32 ---
}

@(private)
no_acl :: proc(fd: posix.FD) -> bool {
	acl := read_acl(fd, 0x100)
	if acl != nil {release_acl(acl); return false}
	return posix.errno() == .ENOENT
}
