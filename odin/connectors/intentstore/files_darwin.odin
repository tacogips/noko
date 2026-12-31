// Shared Darwin primitives for files anchored in a verified private intent directory.
package intentstore

import "core:c"
import "core:crypto"
import "core:sys/posix"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "flock")
	intent_flock :: proc(fd: posix.FD, operation: c.int) -> c.int ---
	@(private, link_name = "acl_get_fd_np")
	marker_acl_get :: proc(fd: posix.FD, kind: c.int) -> rawptr ---
	@(private, link_name = "acl_free")
	marker_acl_free :: proc(acl: rawptr) -> c.int ---
}

private_directory :: proc(dir: posix.FD) -> bool {
	info: posix.stat_t
	if dir < 0 || posix.fstat(dir, &info) != .OK ||
	   u32(transmute(posix._mode_t)info.st_mode) != 0o040700 || info.st_uid != posix.geteuid() {
		return false
	}
	return no_extended_acl(dir)
}

Publish_Admission :: struct {
	user: rawptr,
	allowed: proc(user: rawptr) -> bool,
}

publish :: proc(dir: posix.FD, final_name: cstring, data: []u8) -> bool {
	return publish_guarded(dir, final_name, data, {})
}

// The admission callback runs on the caller's thread immediately before the
// first possible publication, after the private staging file is synced.
publish_guarded :: proc(dir: posix.FD, final_name: cstring, data: []u8, gate: Publish_Admission) -> bool {
	nonce: [16]u8
	crypto.rand_bytes(nonce[:])
	temp: [len(".signing-") + 32 + 1]u8
	start := copy(temp[:], ".signing-")
	hex := "0123456789abcdef"
	for byte, i in nonce {
		temp[start + 2*i] = hex[byte >> 4]
		temp[start + 2*i + 1] = hex[byte & 15]
	}
	leaf := cstring(&temp[0])
	fd := posix.openat(dir, leaf, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	written := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && write_all(fd, data) && private_regular(fd, len(data))
	full_sync := transmute(posix.FCNTL_Cmd)i32(51) // Darwin F_FULLFSYNC
	synced := written && posix.fcntl(fd, full_sync, c.int(0)) == 0
	closed := posix.close(fd)
	published := synced && closed == .OK && (gate.allowed == nil || gate.allowed(gate.user)) && posix.linkat(dir, leaf, dir, final_name, {}) == .OK
	cleaned := posix.unlinkat(dir, leaf, {}) == .OK
	return published && cleaned && posix.fsync(dir) == .OK
}

private_regular :: proc(fd: posix.FD, size: int) -> bool {
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || info.st_uid != posix.geteuid() ||
	   info.st_nlink != 1 || i64(info.st_size) != i64(size) ||
	   u32(transmute(posix._mode_t)info.st_mode) != 0o100600 {return false}
	acl := marker_acl_get(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		marker_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

@(private)
read_payload :: proc(fd: posix.FD, payload: []u8) -> bool {
	read := 0
	for read < len(payload) {
		rest := payload[read:]
		count := posix.read(fd, raw_data(rest), uint(len(rest)))
		if count < 0 && posix.errno() == .EINTR {continue}
		if count <= 0 || count > len(rest) {return false}
		read += int(count)
	}
	return true
}

read :: proc(dir: posix.FD, leaf: cstring, bytes: []u8) -> bool {
	fd := posix.openat(dir, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false}
	read := read_open(fd, bytes)
	closed := posix.close(fd)
	return read && closed == .OK && posix.fsync(dir) == .OK
}

// Borrows an already-open file, leaving close and directory sync to its owner.
read_open :: proc(fd: posix.FD, bytes: []u8) -> bool {
	return private_regular(fd, len(bytes)) && read_payload(fd, bytes)
}

Publication :: enum {Uncertain, Exists, Durable}

// Create the exact leaf once. A partial or unsynced entry is deliberately
// retained. Reopening it cannot grant another contender the write.
create_once :: proc(dir: posix.FD, leaf: cstring, bytes: []u8) -> Publication {
	fd := posix.openat(dir, leaf, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return .Exists if posix.errno() == .EEXIST else .Uncertain}
	written := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && write_all(fd, bytes) && private_regular(fd, len(bytes))
	full_sync := transmute(posix.FCNTL_Cmd)i32(51) // Darwin F_FULLFSYNC
	synced := written && posix.fcntl(fd, full_sync, c.int(0)) == 0
	closed := posix.close(fd)
	return .Durable if synced && closed == .OK && posix.fsync(dir) == .OK else .Uncertain
}

write_all :: proc(fd: posix.FD, data: []u8) -> bool {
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

no_extended_acl :: proc(fd: posix.FD) -> bool {
	acl := marker_acl_get(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		marker_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

// Checks a user input already opened without following links. Unlike journal
// records its size is supplied by the anchored descriptor.
private_input_stat :: proc(fd: posix.FD, out: ^posix.stat_t) -> bool {
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || info.st_uid != posix.geteuid() ||
	   info.st_size < 0 || info.st_nlink != 1 ||
	   u32(transmute(posix._mode_t)info.st_mode) != 0o100600 {return false}
	if !no_extended_acl(fd) {return false}
	out^ = info
	return true
}

// The persistent empty lock is never unlinked. The caller owns fd and releases
// the exclusive lock by closing it. A contender can retry without blocking.
lock_private :: proc(dir: posix.FD, leaf: cstring) -> posix.FD {
	if !private_directory(dir) {return -1}
	fd := posix.openat(dir, leaf, {.RDWR, .CREAT, .NOFOLLOW, .NONBLOCK, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {return -1}
	if !private_payload_ok(fd, 0) || intent_flock(fd, 2 | 4) != 0 {
		posix.close(fd)
		return -1
	}
	return fd
}

// A reopened, authenticated payload must be fully synced before it can serve
// as durable evidence after an uncertain publication.
sync_payload :: proc(fd: posix.FD) -> bool {
	full_sync := transmute(posix.FCNTL_Cmd)i32(51) // Darwin F_FULLFSYNC
	return posix.fcntl(fd, full_sync, c.int(0)) == 0
}
