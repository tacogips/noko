package google_service_intent

import "core:c"
import "core:sys/posix"

import files "../../intentstore"

@(private)
private_marker_dir :: proc(dir: posix.FD) -> bool {return files.private_directory(dir)}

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
	written := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && files.write_all(fd, bytes[:])
	full_sync := transmute(posix.FCNTL_Cmd)i32(51) // Darwin F_FULLFSYNC
	synced := written && posix.fcntl(fd, full_sync, c.int(0)) == 0
	closed := posix.close(fd)
	if !synced || closed != .OK {return .Uncertain}
	return .Durable if posix.fsync(dir) == .OK else .Uncertain
}
