#+build darwin
package connector_host

// Private descriptor primitives, following the confined protocol of
// odin/localconfig/fs_darwin.odin: walk from "/" with no-follow descriptors and an exact
// kernel spelling check at every prefix, private owner-only modes, no extended ACL, and
// stored leaf spelling by descriptor-relative no-follow attributes. Nothing here creates
// or changes a path. Handles close on every exit.

import libc "core:c"
import "core:sys/posix"
import anydoc "../../anydoc"

foreign import fs_libc "system:c"

@(default_calling_convention = "c")
foreign fs_libc {
	@(private, link_name = "__error")
	fs_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	fs_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	fs_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "renameatx_np")
	fs_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
	@(private, link_name = "flock")
	fs_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "usleep")
	fs_usleep :: proc(us: libc.uint) -> libc.int ---
	@(private, link_name = "getattrlistat")
	fs_getattrlistat :: proc(fd: libc.int, path: cstring, attrs: rawptr, buf: rawptr, size: libc.size_t, options: libc.ulong) -> libc.int ---
}

@(private) EINTR :: 4
@(private) ENOENT :: 2
@(private) EIO :: 5
@(private) EEXIST :: 17
@(private) ENOTDIR :: 20
@(private) EWOULDBLOCK :: 35
@(private) ELOOP :: 62
@(private) RENAME_EXCL :: 4
@(private) MODE_DIR_PRIVATE :: 0o040700
@(private) MODE_FILE_PRIVATE :: 0o100600
@(private) S_IFMT :: 0o170000
@(private) S_IFREG :: 0o100000
@(private) FSOPT_NOFOLLOW :: 0x1
@(private) ATTR_CMN_NAME :: 0x1

MAX_PATH_BYTES :: 1023
MAX_LEAF_BYTES :: anydoc.MAX_NAME_BYTES
MAX_READ_CALLS :: 16384
READ_CHUNK :: 65536

@(private)
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
	ctime_s, ctime_ns:          i64,
	mtime_s, mtime_ns:          i64,
}

@(private)
meta_of :: proc(s: posix.stat_t) -> (m: Meta, ok: bool) {
	if s.st_size < 0 {return {}, false}
	return Meta{
			device = u64(u32(s.st_dev)),
			inode = u64(s.st_ino),
			links = u64(s.st_nlink),
			size = u64(s.st_size),
			uid = u32(s.st_uid),
			mode = u32(transmute(posix._mode_t)s.st_mode),
			ctime_s = i64(s.st_ctim.tv_sec),
			ctime_ns = i64(s.st_ctim.tv_nsec),
			mtime_s = i64(s.st_mtim.tv_sec),
			mtime_ns = i64(s.st_mtim.tv_nsec),
		},
		true
}

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	if fd < 0 {return {}, false}
	for attempt in 0 ..= 16 {
		s: posix.stat_t
		if posix.fstat(posix.FD(fd), &s) == .OK {return meta_of(s)}
		if fs_errno()^ != EINTR || attempt == 16 {return {}, false}
	}
	return {}, false
}

// found=false with ok=true means the name does not exist.
@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, ok: bool, found: bool) {
	for attempt in 0 ..= 16 {
		s: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) == .OK {
			mm, mok := meta_of(s)
			return mm, mok, true
		}
		err := fs_errno()^
		if err == ENOENT {return {}, true, false}
		if err != EINTR || attempt == 16 {return {}, false, false}
	}
	return {}, false, false
}

@(private)
Cname :: struct {
	buf: [anydoc.MAX_NAME_BYTES + 1]u8,
	ok:  bool,
}

@(private)
cname :: proc(name: string) -> Cname {
	c: Cname
	if len(name) == 0 || len(name) > anydoc.MAX_NAME_BYTES {return c}
	copy(c.buf[:], name)
	c.ok = true
	return c
}

@(private)
cptr :: proc(c: ^Cname) -> cstring {
	return cstring(&c.buf[0])
}

@(private)
fd_acl_none :: proc(fd: i32) -> bool {
	if fd < 0 {return false}
	for attempt in 0 ..= 16 {
		acl := fs_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
		if acl != nil {
			fs_acl_free(acl)
			return false
		}
		err := fs_errno()^
		if err == ENOENT {return true}
		if err != EINTR || attempt == 16 {return false}
	}
	return false
}

@(private)
getpath_equals :: proc(fd: i32, want: string) -> bool {
	if fd < 0 || len(want) == 0 || len(want) >= 1024 {return false}
	path: [1024]u8
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 {return false}
	n := 0
	for n < len(path) && path[n] != 0 {n += 1}
	if n == len(path) || n != len(want) {return false}
	for i in 0 ..< n {
		if path[i] != want[i] {return false}
	}
	return true
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

// An absolute spelling of 2 to 1023 bytes, no backslash, no trailing slash, every
// component a valid Anydoc name. Never expanded or normalized.
valid_abs :: proc(s: string) -> bool {
	if len(s) < 2 || len(s) > MAX_PATH_BYTES || s[0] != '/' {return false}
	for i in 0 ..< len(s) {
		if s[i] == '\\' {return false}
	}
	start := 1
	for i in 1 ..= len(s) {
		if i == len(s) || s[i] == '/' {
			if !anydoc.name_ok(s[start:i]) {return false}
			start = i + 1
		}
	}
	return true
}

@(private)
open_error :: proc() -> Reason {
	switch fs_errno()^ {
	case ENOENT: return .Missing
	case ELOOP, ENOTDIR: return .Unsafe
	}
	return .IO
}

@(private)
dir_private :: proc(fd: i32) -> (Meta, bool) {
	m, ok := fd_meta(fd)
	if !ok || m.inode == 0 || m.mode != MODE_DIR_PRIVATE || m.uid != u32(posix.geteuid()) || !fd_acl_none(fd) {
		return {}, false
	}
	return m, true
}

// Walk root and return a pinned private 0700 directory descriptor and its identity.
@(private)
walk_private_dir :: proc(root: string) -> (fd: i32, meta: Meta, r: Reason) {
	if !valid_abs(root) {return -1, {}, .Invalid_Request}
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if cur < 0 {return -1, {}, .IO}
	keep := false
	defer if !keep {close_fd(cur)}
	start := 1
	for start < len(root) {
		end := start
		for end < len(root) && root[end] != '/' {end += 1}
		c := cname(root[start:end])
		if !c.ok {return -1, {}, .Unsafe}
		next := i32(posix.openat(posix.FD(cur), cptr(&c), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if next < 0 {return -1, {}, open_error()}
		if !getpath_equals(next, root[:end]) {
			close_fd(next)
			return -1, {}, .Unsafe
		}
		close_fd(cur)
		cur = next
		start = end + 1
	}
	m, ok := dir_private(cur)
	if !ok || !getpath_equals(cur, root) {return -1, {}, .Unsafe}
	keep = true
	return cur, m, .None
}

// The leaf spelling stored in the directory entry, never a case or normalization alias.
@(private)
stored_name_equals :: proc(dir: i32, name: cstring, want: string) -> bool {
	Attrlist :: struct {
		bitmapcount: u16,
		reserved:    u16,
		commonattr:  u32,
		volattr:     u32,
		dirattr:     u32,
		fileattr:    u32,
		forkattr:    u32,
	}
	attrs := Attrlist {
		bitmapcount = 5,
		commonattr  = ATTR_CMN_NAME,
	}
	buf: [1024]u8
	le32 :: proc(b: []u8) -> u32 {
		return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24
	}
	for _ in 0 ..= 16 {
		if fs_getattrlistat(libc.int(dir), name, &attrs, &buf[0], libc.size_t(len(buf)), FSOPT_NOFOLLOW) == 0 {
			total := int(le32(buf[0:]))
			off := int(i32(le32(buf[4:])))
			length := int(le32(buf[8:]))
			start := 4 + off
			if total > len(buf) || length < 1 || off < 0 || start < 12 || start + length > len(buf) {return false}
			return string(buf[start:start + length - 1]) == want
		}
		if fs_errno()^ != EINTR {return false}
	}
	return false
}

@(private)
read_fd_exact :: proc(fd: i32, dst: []u8) -> (int, bool) {
	done, interrupted := 0, 0
	for done < len(dst) {
		want: int = len(dst) - done
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), uint(want))
		if n < 0 {
			if fs_errno()^ != EINTR || interrupted >= 16 {return done, false}
			interrupted += 1
			continue
		}
		if n == 0 {break}
		done += int(n)
		interrupted = 0
	}
	return done, true
}

@(private)
write_fd_all :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(data) {
		want: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(want))
		if n < 0 {
			if fs_errno()^ != EINTR || interrupted >= 16 {return false}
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
fullsync :: proc(fd: i32) -> bool {
	return posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0
}
