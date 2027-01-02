#+build darwin
package main

import "core:strings"
import "core:sys/posix"
import sch "../../eventschedules"
import localconfig "../../localconfig"

foreign import ees_fs "system:c"

when ODIN_ARCH == .amd64 {
	@(private = "file")
	EES_STATFS_FLAG_SUFFIX :: "$INODE64"
} else {
	@(private = "file")
	EES_STATFS_FLAG_SUFFIX :: ""
}

// Darwin's 64-bit-inode struct statfs in sys/mount.h.
@(private = "file")
Ees_Ancestor_Filesystem :: struct {
	block_size: u32,
	io_size: i32,
	blocks, free, available, files, free_files: u64,
	fs_id: [2]i32,
	owner, kind, flags, subtype: u32,
	name: [16]u8,
	mount, source: [1024]u8,
	extended_flags: u32,
	reserved: [7]u32,
}
#assert(size_of(Ees_Ancestor_Filesystem) == 2168)
#assert(offset_of(Ees_Ancestor_Filesystem, flags) == 64)

foreign ees_fs {
	@(private = "file", link_name = "fstatfs" + EES_STATFS_FLAG_SUFFIX)
	ees_ancestor_statfs :: proc "c" (fd: i32, out: ^Ees_Ancestor_Filesystem) -> i32 ---
}

@(private)
Ees_Account_Home_Matches :: #type proc(uid: posix.uid_t, candidate: string) -> bool

@(private)
ees_ancestor_descriptor_matches :: proc(path: []u8, prefix: string) -> bool {
	end := strings.index_byte(string(path), 0)
	return end > 0 && string(path[:end]) == prefix
}

@(private)
ees_ancestor_owner :: proc(euid, owner: posix.uid_t, ancestor: bool) -> bool {
	return ancestor && euid != 0 && euid == owner
}

@(private)
ees_ancestor_home_matches :: proc(euid: posix.uid_t, prefix: string, path: []u8, local: bool,
		account: Ees_Account_Home_Matches) -> bool {
	return local && ees_ancestor_descriptor_matches(path, prefix) && account(euid, prefix)
}

@(private)
ees_base_component :: proc(fd: i32, st: posix.stat_t, prefix: string, ancestor: bool,
		account: Ees_Account_Home_Matches) -> bool {
	euid := posix.geteuid()
	eligible := ees_ancestor_owner(euid, st.st_uid, ancestor)
	acl := ees_acl_read(fd, eligible)
	if acl == .Absent do return true
	if acl != .Delete_Deny do return false

	fs: Ees_Ancestor_Filesystem
	if ees_ancestor_statfs(fd, &fs) != 0 do return false
	local := fs.flags & 0x1000 != 0 // MNT_LOCAL
	if !local do return false

	path: [1024]u8 // F_GETPATH requires MAXPATHLEN bytes
	for &b in path do b = 0xff
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 do return false
	return ees_ancestor_home_matches(euid, prefix, path[:], local, account)
}

@(private = "file")
ees_base_local_component :: proc(fd: i32, st: posix.stat_t, prefix: string, ancestor: bool) -> bool {
	return ees_base_component(fd, st, prefix, ancestor, ees_local_account_home)
}

@(private = "file")
ees_base_for_events :: proc(root: string) -> (string, bool) {
	if !strings.has_suffix(root, "/events") || !localconfig.valid_root(root) do return "", false
	base := root[:len(root)-len("/events")]
	return base, localconfig.valid_root(base)
}

ees_remote_pin_base :: proc(host: ^Ees_Sources) -> bool {
	return ees_pin_base_with_check(host, ees_base_local_component)
}

@(private)
ees_pin_base_with_check :: proc(host: ^Ees_Sources, check: Ees_Directory_Check) -> bool {
	r := &host.remote
	base, valid := ees_base_for_events(host.config.root)
	if !valid || check == nil do return false
	r.base = base
	r.base_fd, _ = ees_walk_directory(r.base, check)
	if r.base_fd < 0 || posix.fstat(posix.FD(r.base_fd), &r.base_info) != .OK ||
	   !sch.root_admitted(ees_meta(r.base_info)) || !ees_remote_no_acl(r.base_fd) ||
	   !ees_remote_no_acl(host.config.root_fd) {
		return false
	}
	return ees_base_current_with_check(host, check)
}

@(private)
ees_remote_base_current :: proc(host: ^Ees_Sources) -> bool {
	return ees_base_current_with_check(host, ees_base_local_component)
}

@(private)
ees_base_current_with_check :: proc(host: ^Ees_Sources, check: Ees_Directory_Check) -> bool {
	r := &host.remote
	base_path, valid := ees_base_for_events(host.config.root)
	if !valid || r.base != base_path || check == nil do return false
	fd, found := ees_walk_directory(base_path, check)
	if found != .Ok do return false
	base, named, opened: posix.stat_t
	ok := posix.fstat(posix.FD(fd), &base) == .OK && ees_same_file(base, r.base_info) &&
		sch.root_admitted(ees_meta(base)) && ees_remote_no_acl(fd) &&
		posix.fstatat(posix.FD(fd), "events", &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		posix.fstat(posix.FD(host.config.root_fd), &opened) == .OK &&
		ees_same_file(named, opened) && sch.root_admitted(ees_meta(named)) && ees_remote_no_acl(host.config.root_fd)
	return posix.close(posix.FD(fd)) == .OK && ok
}
