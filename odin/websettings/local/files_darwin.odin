#+build darwin
package websettings_local

// Private descriptor checks. The store directory is walked from "/" with
// no-follow opens and must be owner-only 0700 without an ACL. Files are owned
// single-link 0600 regular files. Nothing here repairs or loosens access.

import "core:sys/posix"
import "core:time"

foreign import settings_libc "system:c"

@(default_calling_convention = "c")
foreign settings_libc {
	@(private, link_name = "__error")
	ws_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	ws_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	ws_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	ws_flock :: proc(fd: i32, op: i32) -> i32 ---
}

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
ACL_TYPE_EXTENDED :: 0x100
// Bounded so a contended store never stalls the single host loop for long.
@(private)
LOCK_POLLS :: 20
@(private)
LOCK_WAIT :: 5 * time.Millisecond
@(private)
DB_NAME :: "settings.db"
@(private)
JOURNAL_NAME :: "settings.db-journal"

@(private)
Identity :: struct {
	device, inode: u64,
}

@(private)
Meta :: struct {
	id:        Identity,
	links:     u64,
	uid, mode: u32,
}

@(private)
meta_of :: proc(st: ^posix.stat_t) -> Meta {
	return Meta {
		{u64(u32(st.st_dev)), u64(st.st_ino)},
		u64(st.st_nlink),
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
	return {}, false, ws_errno()^ == ENOENT
}

@(private)
acl_absent :: proc(fd: i32) -> bool {
	acl := ws_acl_get(fd, ACL_TYPE_EXTENDED)
	if acl != nil {
		ws_acl_free(acl)
		return false
	}
	return ws_errno()^ == ENOENT
}

@(private)
private_file :: proc(m: Meta, device: u64) -> bool {
	return m.mode == 0o100600 && m.links == 1 && m.uid == u32(posix.geteuid()) && m.id.device == device
}

// Pinned owner-only directory with the spelling the kernel reports. The caller
// closes it.
@(private)
open_private_dir :: proc(path: string) -> (fd: i32, meta: Meta, ok: bool) {
	if len(path) < 2 || len(path) > PATH_LIMIT || path[0] != '/' || path[len(path) - 1] == '/' {return -1, {}, false}
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if cur < 0 {return -1, {}, false}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {continue}
		part := path[start:i]
		start = i + 1
		name: [256]u8
		if len(part) == 0 || len(part) >= len(name) || part == "." || part == ".." {
			posix.close(posix.FD(cur))
			return -1, {}, false
		}
		copy(name[:], part)
		next := i32(posix.openat(posix.FD(cur), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		posix.close(posix.FD(cur))
		if next < 0 {return -1, {}, false}
		cur = next
		m, mok := fd_meta(cur)
		safe := mok && m.mode & 0o170000 == 0o040000
		if i == len(path) {
			safe = safe && m.mode == 0o040700 && m.uid == u32(posix.geteuid())
		} else {
			safe = safe && (m.uid == 0 || m.uid == u32(posix.geteuid())) && m.mode & 0o022 == 0
		}
		if !safe {
			posix.close(posix.FD(cur))
			return -1, {}, false
		}
		meta = m
	}
	got: [1024]u8
	spelled := posix.fcntl(posix.FD(cur), transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &got) == 0
	n := 0
	for n < len(got) && got[n] != 0 {n += 1}
	if !acl_absent(cur) || !spelled || string(got[:n]) != path {
		posix.close(posix.FD(cur))
		return -1, {}, false
	}
	return cur, meta, true
}

// Bounded advisory lock. Contention is Busy, never an endless wait.
@(private)
lock_dir :: proc(fd: i32) -> bool {
	for _ in 0 ..< LOCK_POLLS {
		if ws_flock(fd, LOCK_EX | LOCK_NB) == 0 {return true}
		if ws_errno()^ != EINTR {time.sleep(LOCK_WAIT)}
	}
	return false
}

// Only the database and its rollback journal may live in the directory.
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
		ws_errno()^ = 0
		entry := posix.readdir(dir)
		if entry == nil {return entries, ws_errno()^ == 0}
		leaf := string(cstring(rawptr(&entry.d_name[0])))
		if leaf == "." || leaf == ".." {continue}
		if leaf != DB_NAME && leaf != JOURNAL_NAME {return entries, false}
		entries += 1
	}
}

// Exclusive creation with mode 0600 forced against the umask.
@(private)
create_database_file :: proc(dir: i32) -> bool {
	fd := i32(posix.openat(posix.FD(dir), DB_NAME, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return false}
	defer posix.close(posix.FD(fd))
	return posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK &&
		posix.fsync(posix.FD(fd)) == .OK && posix.fsync(posix.FD(dir)) == .OK
}
