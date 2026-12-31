package google_service_intent

import "core:c"
import "core:sys/posix"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "acl_get_fd_np")
	marker_acl_get :: proc(fd: posix.FD, kind: c.int) -> rawptr ---
	@(private, link_name = "acl_free")
	marker_acl_free :: proc(acl: rawptr) -> c.int ---
}

@(private)
marker_name :: proc(id: ID, name: ^[42]u8) -> bool {
	if id == {} {return false}
	digits := "0123456789abcdef"
	for byte, index in id {
		name[2 * index] = digits[byte >> 4]
		name[2 * index + 1] = digits[byte & 15]
	}
	copy(name[32:], ".consumed")
	name[41] = 0
	return true
}

@(private)
private_marker_dir :: proc(dir: posix.FD) -> bool {
	info: posix.stat_t
	if dir < 0 || posix.fstat(dir, &info) != .OK ||
	   u32(transmute(posix._mode_t)info.st_mode) != 0o040700 || info.st_uid != posix.geteuid() {
		return false
	}
	acl := marker_acl_get(dir, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		marker_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

// dir is borrowed from the caller's verified, anchored private application
// directory. Any irregular entry under the exact ID also prevents dispatch.
marker_at :: proc(dir: posix.FD, id: ID) -> Marker {
	name: [42]u8
	if !marker_name(id, &name) || !private_marker_dir(dir) {return .Uncertain}
	info: posix.stat_t
	if posix.fstatat(dir, cstring(&name[0]), &info, {.SYMLINK_NOFOLLOW}) != .OK {
		return .Absent if posix.errno() == .ENOENT else .Uncertain
	}
	if u32(transmute(posix._mode_t)info.st_mode) != 0o100600 ||
	   info.st_uid != posix.geteuid() || info.st_nlink != 1 ||
	   info.st_size != size_of(Digest) {return .Uncertain}
	return .Present
}

// The exclusive directory entry chooses the only contender that can return
// Durable. It is never rolled back, including on a partial write or sync
// failure. The caller retains ownership of the directory descriptor.
consume_at :: proc(dir: posix.FD, id: ID, digest: Digest) -> Consumption {
	name: [42]u8
	if !marker_name(id, &name) || !private_marker_dir(dir) {return .Uncertain}
	fd := posix.openat(dir, cstring(&name[0]), {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		if posix.errno() == .EEXIST {return .Already_Consumed}
		return .Uncertain
	}
	bytes := digest
	written := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && marker_write(fd, bytes[:])
	full_sync := transmute(posix.FCNTL_Cmd)i32(51) // Darwin F_FULLFSYNC
	synced := written && posix.fcntl(fd, full_sync, c.int(0)) == 0
	closed := posix.close(fd)
	if !synced || closed != .OK {return .Uncertain}
	return .Durable if posix.fsync(dir) == .OK else .Uncertain
}

@(private)
marker_write :: proc(fd: posix.FD, data: []u8) -> bool {
	written := 0
	for written < len(data) {
		rest := data[written:]
		count := posix.write(fd, raw_data(rest), uint(len(rest)))
		if count < 0 && posix.errno() == .EINTR {continue}
		if count <= 0 || count > len(rest) {return false}
		written += int(count)
	}
	return true
}
