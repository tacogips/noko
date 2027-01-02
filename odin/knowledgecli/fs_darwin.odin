#+build darwin
package knowledgecli

// Descriptor-relative host access: the store directory, one input file, the
// stdin pipe and the output streams. Paths are absolute and walked one
// component at a time with O_NOFOLLOW, so no component may be a link. No
// output path exists anywhere in this package.

import kn "../knowledge"
import "core:c"
import "core:mem"
import "core:sys/posix"

foreign import kc_libc "system:c"

@(default_calling_convention = "c")
foreign kc_libc {
	@(private, link_name = "__error")
	kc_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	kc_flock :: proc(fd: i32, op: i32) -> i32 ---
	@(private, link_name = "acl_get_fd_np")
	kc_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	kc_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private)
EINTR :: 4
@(private)
IO_RETRIES :: 16
@(private)
EINTR_RETRIES :: 8
@(private)
EAGAIN_SPINS :: 100_000
@(private)
MAX_COMPONENT :: 255
@(private)
EAGAIN :: 35
@(private)
READ_CHUNK :: 1 << 20
@(private)
MODE_TYPE :: 0o170000
@(private)
MODE_REGULAR :: 0o100000

@(private)
Identity :: struct {
	device, inode, links, size: u64,
	mode, uid:                  u32,
}

@(private)
identity_of :: proc(st: posix.stat_t) -> Identity {
	return Identity{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(max(st.st_size, 0)), u32(transmute(posix._mode_t)st.st_mode), u32(st.st_uid)}
}

@(private)
fd_identity :: proc(fd: i32) -> (id: Identity, ok: bool) {
	for attempt in 0 ..= EINTR_RETRIES {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK {
			if st.st_size < 0 {return {}, false}
			return identity_of(st), true
		}
		if kc_errno()^ != EINTR || attempt == EINTR_RETRIES {return {}, false}
	}
	return {}, false
}

@(private)
leaf_identity :: proc(dir: i32, name: cstring) -> (id: Identity, ok: bool) {
	for attempt in 0 ..= EINTR_RETRIES {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
			return identity_of(st), true
		}
		if kc_errno()^ != EINTR || attempt == EINTR_RETRIES {return {}, false}
	}
	return {}, false
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

// The next component of an absolute path after position at (which points just
// past a slash). Empty, dot and dot-dot components make the path unsafe.
@(private)
component :: proc(path: string, at: ^int) -> (name: string, last: bool, ok: bool) {
	start := at^
	end := start
	for end < len(path) && path[end] != '/' {end += 1}
	name = path[start:end]
	if len(name) == 0 || len(name) > MAX_COMPONENT || name == "." || name == ".." {return "", false, false}
	last = end == len(path)
	at^ = end + 1
	return name, last, true
}

@(private)
open_component :: proc(dir: i32, name: string, directory: bool) -> i32 {
	buf: [MAX_COMPONENT + 1]u8
	copy(buf[:], name)
	buf[len(name)] = 0
	for _ in 0 ..= EINTR_RETRIES {
		fd: i32
		if directory {
			fd = i32(posix.openat(posix.FD(dir), cstring(raw_data(buf[:])), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		} else {
			fd = i32(posix.openat(posix.FD(dir), cstring(raw_data(buf[:])), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		}
		if fd >= 0 || kc_errno()^ != EINTR {return fd}
	}
	return -1
}

// Walk an absolute path to its parent directory without following any link.
// Returns the parent descriptor and the leaf name; the caller closes the fd.
@(private)
walk_parent :: proc(path: string) -> (parent: i32, leaf: string, ok: bool) {
	if len(path) < 2 || path[0] != '/' || len(path) > MAX_PATH {return -1, "", false}
	dir := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if dir < 0 {return -1, "", false}
	at := 1
	for {
		name, last, cok := component(path, &at)
		if !cok {
			close_fd(dir)
			return -1, "", false
		}
		if last {return dir, name, true}
		next := open_component(dir, name, true)
		if posix.close(posix.FD(dir)) != .OK {
			close_fd(next)
			return -1, "", false
		}
		if next < 0 {return -1, "", false}
		dir = next
	}
}

// Open the store directory by absolute path. The result is the caller's
// descriptor; store.open takes its own handle from it.
open_store_dir :: proc(path: string) -> (fd: i32, why: kn.Reason) {
	parent, leaf, ok := walk_parent(path)
	if !ok {return -1, .Unsafe_Path}
	fd = open_component(parent, leaf, true)
	if posix.close(posix.FD(parent)) != .OK {
		close_fd(fd)
		return -1, .Unsafe_Path
	}
	if fd < 0 {return -1, .Unsafe_Path}
	return fd, .None
}

@(private)
read_exact :: proc(fd: i32, dst: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(dst) {
		want := min(READ_CHUNK, len(dst) - done)
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), c.size_t(uint(want)))
		if n < 0 {
			if kc_errno()^ != EINTR || interrupted >= IO_RETRIES {return false}
			interrupted += 1
			continue
		}
		if n == 0 {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

// A regular, singly linked file: size bound before allocation, exact read,
// EOF probe, then unchanged identity through the descriptor and the name.
@(private)
read_file :: proc(path: string, limit: int, a: mem.Allocator) -> (data: []u8, t: Transfer) {
	parent, leaf, ok := walk_parent(path)
	if !ok {return nil, .Unsafe}
	defer close_fd(parent)
	name: [MAX_COMPONENT + 1]u8
	copy(name[:], leaf)
	cname := cstring(raw_data(name[:]))
	fd := open_component(parent, leaf, false)
	if fd < 0 {return nil, .Unsafe}
	defer close_fd(fd)
	before, bok := fd_identity(fd)
	if !bok {return nil, .Read_Error}
	if before.mode & MODE_TYPE != MODE_REGULAR || before.links != 1 {return nil, .Not_Regular}
	if before.size > u64(limit) {return nil, .Too_Large}
	buf, err := make([]u8, int(before.size), a)
	if err != .None {return nil, .Memory}
	if !read_exact(fd, buf) {
		delete(buf, a)
		return nil, .Short
	}
	probe: [1]u8
	for {
		n := posix.read(posix.FD(fd), raw_data(probe[:]), 1)
		if n < 0 && kc_errno()^ == EINTR {continue}
		if n != 0 {
			delete(buf, a)
			return nil, .Changed
		}
		break
	}
	after, aok := fd_identity(fd)
	named, nok := leaf_identity(parent, cname)
	if !aok || !nok || after != before || named.device != before.device || named.inode != before.inode {
		delete(buf, a)
		return nil, .Changed
	}
	return buf, .None
}

// Standard input read to EOF with a one-byte excess probe.
@(private)
read_stdin :: proc(fd: i32, limit: int, a: mem.Allocator) -> (data: []u8, t: Transfer) {
	capacity := min(64 * 1024, limit + 1)
	buf, err := make([]u8, capacity, a)
	if err != .None {return nil, .Memory}
	used, interrupted := 0, 0
	for {
		if used == len(buf) {
			if used > limit {
				delete(buf, a)
				return nil, .Too_Large
			}
			bigger, gerr := make([]u8, min(len(buf) * 2, limit + 1), a)
			if gerr != .None {
				delete(buf, a)
				return nil, .Memory
			}
			copy(bigger, buf[:used])
			delete(buf, a)
			buf = bigger
		}
		want := min(READ_CHUNK, len(buf) - used)
		n := posix.read(posix.FD(fd), raw_data(buf[used:]), c.size_t(uint(want)))
		if n < 0 {
			if kc_errno()^ == EINTR && interrupted < IO_RETRIES {
				interrupted += 1
				continue
			}
			delete(buf, a)
			return nil, .Read_Error
		}
		if n == 0 {break}
		used += int(n)
		interrupted = 0
		if used > limit {
			delete(buf, a)
			return nil, .Too_Large
		}
	}
	out, oerr := make([]u8, used, a)
	if oerr != .None {
		delete(buf, a)
		return nil, .Memory
	}
	copy(out, buf[:used])
	delete(buf, a)
	return out, .None
}

// Complete the write or report failure; a partial write is never retried
// past an error. Callers publish only whole buffers.
write_all :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted, blocked := 0, 0, 0
	for done < len(data) {
		rest := data[done:]
		n := posix.write(posix.FD(fd), raw_data(rest), c.size_t(len(rest)))
		if n < 0 {
			err := kc_errno()^
			if err == EINTR && interrupted < IO_RETRIES {
				interrupted += 1
				continue
			}
			if err == EAGAIN && blocked < EAGAIN_SPINS {
				blocked += 1
				continue
			}
			return false
		}
		if n == 0 || int(n) > len(rest) {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

is_terminal :: proc(fd: i32) -> bool {
	return bool(posix.isatty(posix.FD(fd)))
}
