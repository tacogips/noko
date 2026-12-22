#+build darwin
package keylocal

// Private descriptor checks. Directories are walked from "/" with no-follow
// opens. The final directory is owner-only 0700 without an ACL and spelled as
// the kernel reports it. Files are owned single-link 0600 regular files without
// an ACL. Nothing here repairs or loosens access.

import "core:c"
import "core:sys/posix"
import "core:time"

foreign import keys_libc "system:c"

@(default_calling_convention = "c")
foreign keys_libc {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	sys_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	sys_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	sys_flock :: proc(fd: i32, op: i32) -> i32 ---
}

@(private)
PATH_LIMIT :: 1000
@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
F_GETPATH :: 50
@(private)
F_FULLFSYNC :: 51
@(private)
LOCK_POLLS :: 80
@(private)
LOCK_WAIT :: 25 * time.Millisecond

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
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, ok: bool) {
	st: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
		return meta_of(&st), true, true
	}
	return {}, false, sys_errno()^ == ENOENT
}

@(private)
acl_free_of :: proc(fd: i32) -> bool {
	acl := sys_acl_get(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		sys_acl_free(acl)
		return false
	}
	return sys_errno()^ == ENOENT
}

@(private)
private_dir :: proc(m: Meta) -> bool {
	return m.mode == 0o040700 && m.uid == u32(posix.geteuid())
}

@(private)
private_file :: proc(m: Meta, device: u64) -> bool {
	return m.mode == 0o100600 && m.links == 1 && m.uid == u32(posix.geteuid()) && m.device == device
}

// Absolute and bounded, with no empty, dot or dot-dot component and no NUL.
path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > PATH_LIMIT || path[0] != '/' || path[len(path) - 1] == '/' {return false}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {
			if path[i] == 0 {return false}
			continue
		}
		part := path[start:i]
		start = i + 1
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." {return false}
	}
	return true
}

@(private)
spelled_as :: proc(fd: i32, want: string) -> bool {
	got: [1024]u8
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &got) != 0 {return false}
	n := 0
	for n < len(got) && got[n] != 0 {n += 1}
	return n < len(got) && string(got[:n]) == want
}

// Pinned owner-only directory. The caller closes it.
@(private)
open_private_dir :: proc(path: string) -> (fd: i32, meta: Meta, ok: bool) {
	if !path_ok(path) {return -1, {}, false}
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if cur < 0 {return -1, {}, false}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {continue}
		name: [256]u8
		copy(name[:255], path[start:i])
		start = i + 1
		next := i32(posix.openat(posix.FD(cur), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		posix.close(posix.FD(cur))
		if next < 0 {return -1, {}, false}
		cur = next
		m, mok := fd_meta(cur)
		final := i == len(path)
		safe := mok && m.mode & 0o170000 == 0o040000
		if final {
			safe = safe && private_dir(m)
		} else {
			safe = safe && (m.uid == 0 || m.uid == u32(posix.geteuid())) && m.mode & 0o022 == 0
		}
		if !safe {
			posix.close(posix.FD(cur))
			return -1, {}, false
		}
		meta = m
	}
	if !acl_free_of(cur) || !spelled_as(cur, path) {
		posix.close(posix.FD(cur))
		return -1, {}, false
	}
	return cur, meta, true
}

// Bounded advisory lock. Contention is Busy, never an endless wait.
@(private)
lock_dir :: proc(fd: i32) -> bool {
	for _ in 0 ..< LOCK_POLLS {
		if sys_flock(fd, LOCK_EX | LOCK_NB) == 0 {return true}
		if sys_errno()^ != EINTR {time.sleep(LOCK_WAIT)}
	}
	return false
}

@(private)
sync_full :: proc(fd: i32) -> bool {
	return posix.fsync(posix.FD(fd)) == .OK && posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_FULLFSYNC)) == 0
}

// Exclusive creation with mode 0600 forced against the umask.
@(private)
create_private :: proc(dir: i32, name: cstring) -> (fd: i32, meta: Meta, ok: bool) {
	fd = i32(posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return -1, {}, false}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {
		posix.close(posix.FD(fd))
		return -1, {}, false
	}
	meta, ok = fd_meta(fd)
	return fd, meta, ok
}

// Remove a name only while it is still the object this process created.
@(private)
unlink_owned :: proc(dir: i32, name: cstring, made: Meta) {
	m, found, ok := named_meta(dir, name)
	if ok && found && m.inode == made.inode && m.device == made.device {
		_ = posix.unlinkat(posix.FD(dir), name, {})
	}
}

@(private)
write_bytes :: proc(fd: i32, data: []u8) -> bool {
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

// Only the database and its rollback journal may live in the key directory.
@(private)
dir_contents :: proc(fd: i32) -> (entries: int, ok: bool) {
	own := posix.openat(posix.FD(fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {})
	if i32(own) < 0 {return 0, false}
	dir := posix.fdopendir(own)
	if dir == nil {
		posix.close(own)
		return 0, false
	}
	defer _ = posix.closedir(dir)
	for {
		sys_errno()^ = 0
		item := posix.readdir(dir)
		if item == nil {return entries, sys_errno()^ == 0}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		if leaf != "keys.db" && leaf != "keys.db-journal" {return entries, false}
		entries += 1
	}
}
