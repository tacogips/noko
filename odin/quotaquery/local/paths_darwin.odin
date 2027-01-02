#+build darwin
package quotalocal

import "core:sys/posix"
import q "../../agentquota"

foreign import libc "system:c"
foreign libc {
	@(private, link_name = "acl_get_fd_np")
	acl_get :: proc "c" (fd: posix.FD, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	acl_free :: proc "c" (acl: rawptr) -> i32 ---
	@(private, link_name = "acl_get_entry")
	acl_entry :: proc "c" (acl: rawptr, which: i32, entry: ^rawptr) -> i32 ---
	@(private, link_name = "acl_get_tag_type")
	acl_tag :: proc "c" (entry: rawptr, tag: ^i32) -> i32 ---
	@(private, link_name = "acl_valid")
	acl_valid :: proc "c" (acl: rawptr) -> i32 ---
}

@(private)
Path_Kind :: enum { Ancestor, Private_Dir, Executable }

@(private)
path_error :: proc(kind: Path_Kind, err: posix.Errno) -> q.Code {
	#partial switch err {
	case .ENOENT: return .Unavailable if kind == .Executable else .Denied
	case .ELOOP, .ENOTDIR, .EACCES, .EPERM: return .Denied
	}
	return .Temporary
}

@(private)
stat_id :: proc(st: ^posix.stat_t) -> Identity {
	return {u64(u32(st.st_dev)), u64(st.st_ino)}
}

@(private)
owned_mode :: proc(st: ^posix.stat_t, kind: Path_Kind) -> bool {
	mode := u32(transmute(posix._mode_t)st.st_mode)
	uid := posix.geteuid()
	if st.st_ino == 0 || mode & 0o022 != 0 {return false}
	switch kind {
	case .Ancestor:
		return posix.S_ISDIR(st.st_mode) && (st.st_uid == uid || st.st_uid == 0)
	case .Private_Dir:
		return st.st_uid == uid && mode == 0o040700
	case .Executable:
		return posix.S_ISREG(st.st_mode) && st.st_uid == uid &&
		       mode & 0o7000 == 0 && mode & 0o100 != 0
	}
	return false
}

// Darwin home directories can carry a deny-delete ACL. Deny entries do
// not grant an untrusted principal access. A leaf still requires no ACL.
@(private)
deny_only_acl :: proc(acl: rawptr) -> bool {
	if acl_valid(acl) != 0 {return false}
	which: i32 = 0 // ACL_FIRST_ENTRY
	for _ in 0 ..= 128 {
		entry: rawptr
		if acl_entry(acl, which, &entry) != 0 {return posix.errno() == .EINVAL}
		tag: i32
		if acl_tag(entry, &tag) != 0 || tag != 2 {return false} // ACL_EXTENDED_DENY
		which = -1 // ACL_NEXT_ENTRY
	}
	return false
}

@(private)
verify_fd :: proc(fd: posix.FD, path: string, kind: Path_Kind) -> (Identity, q.Code) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return {}, .Temporary}
	if !owned_mode(&st, kind) {return {}, .Denied}
	acl := acl_get(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		admitted := kind == .Ancestor && deny_only_acl(acl)
		if acl_free(acl) != 0 {return {}, .Cleanup_Failed}
		if !admitted {return {}, .Denied}
	} else if posix.errno() != .ENOENT {
		return {}, .Temporary
	}
	kernel_path: [1024]u8
	if posix.fcntl(fd, transmute(posix.FCNTL_Cmd)i32(50), &kernel_path) != 0 { // F_GETPATH
		return {}, .Temporary
	}
	if kernel_path[len(path)] != 0 || string(kernel_path[:len(path)]) != path {return {}, .Denied}
	return stat_id(&st), .Ok
}

@(private)
close_fd :: proc(fd: posix.FD, code: q.Code) -> q.Code {
	if posix.close(fd) != .OK {return .Cleanup_Failed}
	return code
}

// The whole spelling was validated by localconfig.valid_root before storage.
// Keep the final fd alive to prevent inode reuse through the lease. Each
// intermediate fd is owned only until the next component has been opened.
@(private)
walk :: proc(path: string, kind: Path_Kind) -> (Pin, q.Code) {
	fd := posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, .Temporary}
	if _, code := verify_fd(fd, "/", .Ancestor); code != .Ok {
		return {}, close_fd(fd, code)
	}
	id: Identity
	start := 1
	for end := 1; end <= len(path); end += 1 {
		if end < len(path) && path[end] != '/' {continue}
		leaf_kind := kind if end == len(path) else .Ancestor
		name: [256]u8
		copy(name[:255], path[start:end])
		start = end + 1
		component := cstring(&name[0])
		flags := posix.O_Flags{.NOFOLLOW, .CLOEXEC, .NONBLOCK, .NOCTTY}
		named: posix.stat_t
		if leaf_kind == .Executable {
			// Avoid opening a device or a FIFO in place of an executable.
			if posix.fstatat(fd, component, &named, {.SYMLINK_NOFOLLOW}) != .OK {
				return {}, close_fd(fd, path_error(leaf_kind, posix.errno()))
			}
			if !owned_mode(&named, leaf_kind) {return {}, close_fd(fd, .Denied)}
		} else {
			flags += {.DIRECTORY}
		}
		next := posix.openat(fd, component, flags)
		if next < 0 {return {}, close_fd(fd, path_error(leaf_kind, posix.errno()))}
		if code := close_fd(fd, .Ok); code != .Ok {return {}, close_fd(next, code)}
		fd = next
		current, code := verify_fd(fd, path[:end], leaf_kind)
		if code != .Ok {return {}, close_fd(fd, code)}
		if leaf_kind == .Executable && current != stat_id(&named) {return {}, close_fd(fd, .Denied)}
		id = current
	}
	return {fd, id}, .Ok
}

@(private)
check_pin :: proc(pin: Pin, path: string, kind: Path_Kind) -> q.Code {
	current, code := walk(path, kind)
	if code != .Ok {return code}
	return close_fd(current.fd, .Ok if current.id == pin.id else .Denied)
}

@(private)
drop_pin :: proc(pin: ^Pin) -> q.Code {
	if pin.id.inode == 0 {return .Ok}
	fd := pin.fd
	pin^ = {}
	return close_fd(fd, .Ok)
}
