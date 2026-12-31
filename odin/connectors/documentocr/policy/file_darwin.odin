package documentocr_policy

import "core:c"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import transport "../../transport"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "acl_get_fd_np")
	file_acl :: proc(fd: posix.FD, kind: c.int) -> rawptr ---
	@(private, link_name = "acl_free")
	file_acl_free :: proc(acl: rawptr) -> c.int ---
}

@(private)
file_no_acl :: proc(fd: posix.FD) -> bool {
	acl := file_acl(fd, 0x100)
	if acl != nil {
		file_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

File_Identity :: struct {
	device, inode, parent_device, parent_inode: u64,
}

owner_at :: proc(fd: posix.FD) -> (Owner, bool) {
	info: posix.stat_t
	if fd < 0 || posix.fstat(fd, &info) != .OK || info.st_uid != posix.geteuid() ||
	   u32(transmute(posix._mode_t)info.st_mode) != 0o040700 || !file_no_acl(fd) {return {}, false}
	return {u64(info.st_uid), u64(info.st_dev), u64(info.st_ino)}, true
}

// Walk absolute paths without following links. Policies pass the separately
// anchored application root and require the named file to be under that root.
read_file :: proc(path: string, limit: int, allocator: mem.Allocator, private_root := "", binding := Owner{}) -> (data: []u8, stamp: File_Identity, ok: bool) {
	if !strings.has_prefix(path, "/") || len(path) > 4096 || limit <= 0 {return nil, {}, false}
	if private_root != "" && (!strings.has_prefix(path, private_root) || len(path) <= len(private_root) ||
	    path[len(private_root)] != '/') {return nil, {}, false}
	dir := posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {return nil, {}, false}
	defer if dir >= 0 {posix.close(dir)}
	rest := path[1:]
	private := false
	root_seen := private_root == ""
	for part in strings.split_iterator(&rest, "/") {
		if len(part) == 0 || len(part) > 255 || part == "." || part == ".." ||
		   strings.index_byte(part, 0) >= 0 {return nil, {}, false}
		name: [256]u8
		copy(name[:], part)
		z := cstring(&name[0])
		if len(path) - len(rest) > len(private_root) && private_root != "" {private = true}
		if len(rest) != 0 {
			next := posix.openat(dir, z, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
			if next < 0 {return nil, {}, false}
			closed := posix.close(dir)
			dir = next
			if closed != .OK {return nil, {}, false}
			if private {
				seen, good := owner_at(dir)
				if !good {return nil, {}, false}
				if !root_seen && seen != binding {return nil, {}, false}
				root_seen = true
			}
			continue
		}
		if !root_seen || strings.has_suffix(path, "/") {return nil, {}, false}
		fd := posix.openat(dir, z, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if fd < 0 {return nil, {}, false}
		parent, before: posix.stat_t
		valid := posix.fstat(dir, &parent) == .OK && posix.fstat(fd, &before) == .OK &&
		         posix.S_ISREG(before.st_mode) && before.st_uid == posix.geteuid() &&
		         before.st_nlink == 1 && before.st_size > 0 && i64(before.st_size) <= i64(limit)
		if valid && private_root != "" {valid = u32(transmute(posix._mode_t)before.st_mode) == 0o100600 && file_no_acl(fd)}
		bytes: []u8
		if valid {
			work, err := make([]u8, int(before.st_size), allocator)
			if err == nil {bytes = work}
			valid = err == nil
		}
		published := false
		defer if !published && bytes != nil {
			mem.zero_explicit(raw_data(bytes), len(bytes))
			delete(bytes, allocator)
		}
		after, named: posix.stat_t
		valid = valid && transport.read_exact(i32(fd), bytes) == .Ok &&
		        posix.fstat(fd, &after) == .OK && posix.fstatat(dir, z, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		        same_file(before, after) && same_file(before, named)
		closed := posix.close(fd)
		dir_closed := posix.close(dir)
		dir = -1
		if !valid || closed != .OK || dir_closed != .OK {return nil, {}, false}
		published = true
		return bytes, {u64(before.st_dev), u64(before.st_ino), u64(parent.st_dev), u64(parent.st_ino)}, true
	}
	return nil, {}, false
}

@(private)
same_file :: proc(a, b: posix.stat_t) -> bool {
	return a.st_ino == b.st_ino && a.st_dev == b.st_dev && a.st_size == b.st_size &&
	       a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}
