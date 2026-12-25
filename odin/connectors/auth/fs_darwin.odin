#+build darwin
// Private descriptor primitives, following odin/connectors/host/fs_darwin.odin:
// walk from "/" with no-follow descriptors, owner-only modes, one link and no
// extended ACL. Anything else is refused and never repaired.
package connector_auth

import "core:c"
import "core:sys/posix"

foreign import authlib "system:c"

@(default_calling_convention = "c")
foreign authlib {
	@(private, link_name = "acl_get_fd_np")
	auth_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	auth_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	auth_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "renameat")
	auth_renameat :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring) -> i32 ---
}

@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
LOCK_UN :: 8
@(private)
F_GETPATH :: 50
@(private)
F_FULLFSYNC :: 51

@(private)
Name :: struct {
	buf: [256]u8,
}

// A nul terminated copy of the joined parts; false when it does not fit.
@(private)
name_of :: proc(n: ^Name, parts: ..string) -> bool {
	at := 0
	for p in parts {
		if len(p) > len(n.buf) - 1 - at {return false}
		at += copy(n.buf[at:], p)
	}
	n.buf[at] = 0
	return at > 0
}

@(private)
cstr :: proc(n: ^Name) -> cstring {
	return cstring(&n.buf[0])
}

@(private)
no_acl :: proc(fd: i32) -> bool {
	acl := auth_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		auth_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

@(private)
private_dir :: proc(fd: i32) -> (posix.stat_t, bool) {
	s: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	mode := u32(transmute(posix._mode_t)s.st_mode)
	return s, mode == 0o040700 && s.st_uid == posix.geteuid() && no_acl(fd)
}

// A reader may hold a record that a writer just replaced, which leaves it with
// no link; a second link is refused.
@(private)
private_file :: proc(fd: i32) -> (posix.stat_t, bool) {
	s: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	mode := u32(transmute(posix._mode_t)s.st_mode)
	return s, mode == 0o100600 && s.st_uid == posix.geteuid() && u64(s.st_nlink) <= 1 && no_acl(fd)
}

@(private)
open_status :: proc() -> Status {
	#partial switch posix.errno() {
	case .ENOENT:           return .Absent
	case .ELOOP, .ENOTDIR:  return .Unsafe
	}
	return .IO
}

// The kernel's spelling of fd is exactly want, so no component was a link or a
// case or normalization alias.
@(private)
spelled :: proc(fd: i32, want: string) -> bool {
	path: [1024]u8
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &path) != 0 {return false}
	n := 0
	for n < len(path) && path[n] != 0 {n += 1}
	return string(path[:n]) == want
}

// Opens the child directory `name` of dir, making it first when asked.
@(private)
child_dir :: proc(dir: i32, name: ^Name, create: bool) -> (i32, Status) {
	made := false
	if create {
		if posix.mkdirat(posix.FD(dir), cstr(name), {.IRUSR, .IWUSR, .IXUSR}) == .OK {
			made = true
		} else if posix.errno() != .EEXIST {
			return -1, .IO
		}
	}
	fd := i32(posix.openat(posix.FD(dir), cstr(name), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return -1, open_status()}
	// Only a directory made here gets its mode set, against a narrow umask.
	if made && posix.fchmod(posix.FD(fd), {.IRUSR, .IWUSR, .IXUSR}) != .OK {
		posix.close(posix.FD(fd))
		return -1, .IO
	}
	return fd, .Ok
}

@(private)
walk_root :: proc(root: string, create: bool) -> (i32, Status) {
	if len(root) < 2 || len(root) > 900 || root[0] != '/' || root[len(root) - 1] == '/' {return -1, .Invalid}
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if cur < 0 {return -1, .IO}
	start := 1
	for start < len(root) {
		end := start
		for end < len(root) && root[end] != '/' {end += 1}
		part := root[start:end]
		name: Name
		if part == "" || part == "." || part == ".." || !name_of(&name, part) {
			posix.close(posix.FD(cur))
			return -1, .Invalid
		}
		next, st := child_dir(cur, &name, create && end == len(root))
		posix.close(posix.FD(cur))
		if st != .Ok {return -1, st}
		cur = next
		if !spelled(cur, root[:end]) {
			posix.close(posix.FD(cur))
			return -1, .Unsafe
		}
		start = end + 1
	}
	if _, ok := private_dir(cur); !ok {
		posix.close(posix.FD(cur))
		return -1, .Unsafe
	}
	return cur, .Ok
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		want: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(want))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 {return false}
		done += int(n)
	}
	return true
}

@(private)
full_sync :: proc(fd: i32) -> bool {
	return posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_FULLFSYNC), c.int(0)) == 0
}
