#+build darwin
package manifestlocal

// Trusted local file access for `servicemanifest`. The selected private root is walked
// once by absolute path and then held as a directory handle. Every read opens below
// that handle one component at a time with O_NOFOLLOW. Plugin files are only read as
// bytes. Nothing is executed and no credential path is ever opened.
//
// A file is accepted only when it is regular, singly linked, owned by the current user
// and not writable by group or world. Its identity and metadata must not change across
// the read, and its name must still lead to the same file afterwards.

import sm ".."
import "core:c"
import "core:mem"
import "core:sys/posix"

foreign import local_libc "system:c"

@(default_calling_convention = "c")
foreign local_libc {
	@(private, link_name = "__error")
	local_errno :: proc() -> ^i32 ---
}

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
ENOTDIR :: 20
@(private)
ELOOP :: 62
@(private)
RETRIES :: 8
@(private)
CHUNK :: 1 << 16
@(private)
MAX_ABS_PATH :: 1024
@(private)
MODE_TYPE :: 0o170000
@(private)
MODE_REGULAR :: 0o100000
@(private)
MODE_DIRECTORY :: 0o040000
@(private)
MODE_WRITABLE_BY_OTHERS :: 0o022

// An open root. Close it exactly once.
Root :: struct {
	fd: i32,
}

@(private)
Identity :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
identity_of :: proc(st: ^posix.stat_t) -> Identity {
	return Identity{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(max(st.st_size, 0)), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}
}

@(private)
fd_identity :: proc(fd: i32) -> (id: Identity, ok: bool) {
	for attempt in 0 ..= RETRIES {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK {return identity_of(&st), true}
		if local_errno()^ != EINTR || attempt == RETRIES {return {}, false}
	}
	return {}, false
}

@(private)
leaf_identity :: proc(dir: i32, name: cstring) -> (id: Identity, ok: bool) {
	for attempt in 0 ..= RETRIES {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {return identity_of(&st), true}
		if local_errno()^ != EINTR || attempt == RETRIES {return {}, false}
	}
	return {}, false
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

// A directory the current user owns and that group and world cannot write.
@(private)
private_dir :: proc(fd: i32) -> bool {
	id, ok := fd_identity(fd)
	if !ok {return false}
	return id.mode & MODE_TYPE == MODE_DIRECTORY && id.mode & MODE_WRITABLE_BY_OTHERS == 0 && id.uid == u32(posix.geteuid())
}

@(private)
open_component :: proc(dir: i32, name: string, directory: bool) -> (fd: i32, why: sm.Read_Status) {
	if len(name) == 0 || len(name) > sm.MAX_COMPONENT || name == "." || name == ".." {return -1, .Unsafe}
	buf: [sm.MAX_COMPONENT + 1]u8
	copy(buf[:], name)
	for b in transmute([]u8)name {
		if b == 0 || b == '/' {return -1, .Unsafe}
	}
	cname := cstring(raw_data(buf[:]))
	for _ in 0 ..= RETRIES {
		if directory {
			fd = i32(posix.openat(posix.FD(dir), cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		} else {
			fd = i32(posix.openat(posix.FD(dir), cname, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		}
		if fd >= 0 {return fd, .Ok}
		switch local_errno()^ {
		case EINTR: continue
		case ENOENT: return -1, .Missing
		case ELOOP, ENOTDIR: return -1, .Unsafe
		}
		return -1, .Unreadable
	}
	return -1, .Unreadable
}

// Open the private root by absolute path. No component may be a link.
open_root :: proc(path: string) -> (r: Root, err: sm.Source_Error) {
	if len(path) < 2 || path[0] != '/' || len(path) > MAX_ABS_PATH {return {-1}, .Unsafe_Path}
	dir := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if dir < 0 {return {-1}, .Unreadable}
	start := 1
	for start <= len(path) {
		end := start
		for end < len(path) && path[end] != '/' {end += 1}
		next, why := open_component(dir, path[start:end], true)
		close_fd(dir)
		if why == .Missing {return {-1}, .Missing_File}
		if why != .Ok {return {-1}, .Unsafe_Path}
		dir = next
		start = end + 1
	}
	if !private_dir(dir) {
		close_fd(dir)
		return {-1}, .Unsafe_Path
	}
	return Root{dir}, .None
}

close_root :: proc(r: ^Root) {
	close_fd(r.fd)
	r.fd = -1
}

// The `Fs` seam over an open root. The root must outlive every use of the result.
fs :: proc(r: ^Root) -> sm.Fs {
	return sm.Fs{data = r, read = read_file}
}

@(private)
read_exact :: proc(fd: i32, dst: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(dst) {
		want := min(CHUNK, len(dst) - done)
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), c.size_t(uint(want)))
		if n < 0 {
			if local_errno()^ != EINTR || interrupted >= RETRIES {return false}
			interrupted += 1
			continue
		}
		if n == 0 {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

@(private)
read_file :: proc(data: rawptr, rel: string, limit: int, a: mem.Allocator) -> (out: []byte, status: sm.Read_Status) {
	root := (^Root)(data)
	if root == nil || root.fd < 0 || limit < 0 || len(rel) == 0 || len(rel) > 2 * sm.MAX_REL_PATH + 1 {return nil, .Unsafe}
	dir := i32(posix.dup(posix.FD(root.fd)))
	if dir < 0 {return nil, .Unreadable}
	start := 0
	leaf := ""
	for {
		end := start
		for end < len(rel) && rel[end] != '/' {end += 1}
		name := rel[start:end]
		if end == len(rel) {
			leaf = name
			break
		}
		next, why := open_component(dir, name, true)
		close_fd(dir)
		if why != .Ok {return nil, why}
		dir = next
		if !private_dir(dir) {
			close_fd(dir)
			return nil, .Unsafe
		}
		start = end + 1
	}
	defer close_fd(dir)
	leaf_buf: [sm.MAX_COMPONENT + 1]u8
	copy(leaf_buf[:], leaf)
	cname := cstring(raw_data(leaf_buf[:]))
	fd, opened := open_component(dir, leaf, false)
	if opened != .Ok {return nil, opened}
	defer close_fd(fd)
	before, ok := fd_identity(fd)
	if !ok {return nil, .Unreadable}
	if before.mode & MODE_TYPE != MODE_REGULAR || before.links != 1 || before.mode & MODE_WRITABLE_BY_OTHERS != 0 || before.uid != u32(posix.geteuid()) {
		return nil, .Unsafe
	}
	if before.size > u64(limit) {return nil, .Too_Large}
	buf, err := make([]u8, int(before.size), a)
	if err != nil {return nil, .Out_Of_Memory}
	if !read_exact(fd, buf) {
		delete(buf, a)
		return nil, .Changed
	}
	probe: [1]u8
	for {
		n := posix.read(posix.FD(fd), raw_data(probe[:]), 1)
		if n < 0 && local_errno()^ == EINTR {continue}
		if n != 0 {
			delete(buf, a)
			return nil, .Changed
		}
		break
	}
	after, aok := fd_identity(fd)
	named, nok := leaf_identity(dir, cname)
	if !aok || !nok || after != before || named != before {
		delete(buf, a)
		return nil, .Changed
	}
	return buf, .Ok
}
