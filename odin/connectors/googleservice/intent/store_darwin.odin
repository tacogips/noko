package google_service_intent

import "core:c"
import "core:crypto"
import "core:mem"
import "core:sys/posix"

SIGNING_KEY_FILE :: cstring("signing-v1.key")

// The caller owns a verified private intent-directory descriptor. Apply and
// status always pass false. Only a new preview is allowed to provision a key.
signing_key_at :: proc(dir: posix.FD, new_preview: bool, out: ^Key) -> bool {
	if out == nil {return false}
	mem.zero_explicit(out, size_of(Key))
	if !private_marker_dir(dir) {return false}

	fd := posix.openat(dir, SIGNING_KEY_FILE, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		if posix.errno() != .ENOENT || !new_preview {return false}
		return create_signing_key(dir, out)
	}
	key: Key
	defer mem.zero_explicit(&key, size_of(key))
	read := key_file_ok(fd) && read_key(fd, &key)
	closed := posix.close(fd)
	if !read || closed != .OK || key == {} || posix.fsync(dir) != .OK {return false}
	out^ = key
	return true
}

@(private)
create_signing_key :: proc(dir: posix.FD, out: ^Key) -> bool {
	key: Key
	defer mem.zero_explicit(&key, size_of(key))
	crypto.rand_bytes(key[:])
	if key == {} {return false}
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
	written := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && marker_write(fd, key[:]) && key_file_ok(fd)
	full_sync := transmute(posix.FCNTL_Cmd)i32(51) // Darwin F_FULLFSYNC
	synced := written && posix.fcntl(fd, full_sync, c.int(0)) == 0
	closed := posix.close(fd)
	published := synced && closed == .OK && posix.linkat(dir, leaf, dir, SIGNING_KEY_FILE, {}) == .OK
	cleaned := posix.unlinkat(dir, leaf, {}) == .OK
	if !published || !cleaned || posix.fsync(dir) != .OK {return false}
	out^ = key
	return true
}

@(private)
key_file_ok :: proc(fd: posix.FD) -> bool {
	info: posix.stat_t
	if posix.fstat(fd, &info) != .OK || info.st_uid != posix.geteuid() ||
	   info.st_nlink != 1 || info.st_size != size_of(Key) ||
	   u32(transmute(posix._mode_t)info.st_mode) != 0o100600 {return false}
	acl := marker_acl_get(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl != nil {
		marker_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

@(private)
read_key :: proc(fd: posix.FD, key: ^Key) -> bool {
	read := 0
	for read < len(key^) {
		rest := key[read:]
		count := posix.read(fd, raw_data(rest), uint(len(rest)))
		if count < 0 && posix.errno() == .EINTR {continue}
		if count <= 0 || count > len(rest) {return false}
		read += int(count)
	}
	return true
}
