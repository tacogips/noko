package wrike

import "core:c"
import "core:crypto"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import transport "../transport"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "acl_get_fd_np")
	wrike_acl_get :: proc(fd: posix.FD, kind: c.int) -> rawptr ---
	@(private, link_name = "acl_free")
	wrike_acl_free :: proc(acl: rawptr) -> c.int ---
}

@(private)
no_acl :: proc(fd: posix.FD) -> bool {
	acl := wrike_acl_get(fd, 0x100)
	if acl != nil {
		_ = wrike_acl_free(acl)
		return false
	}
	return posix.errno() == .ENOENT
}

@(private)
intent_dir :: proc(env: ^Env, create: bool, tracker := false) -> posix.FD {
	if !active(env) {return -1}
	name := cstring("wrike-tracker-intents-v1") if tracker else cstring("wrike-intents-v1")
	dir := posix.openat(env.root, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 && create && posix.errno() == .ENOENT {
		if posix.mkdirat(env.root, name, {.IRUSR, .IWUSR, .IXUSR}) != .OK && posix.errno() != .EEXIST {
			return -1
		}
		if posix.fsync(env.root) != .OK {return -1}
		dir = posix.openat(env.root, name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	}
	if dir < 0 {return -1}
	_, private := owner_of(dir)
	if private && no_acl(dir) {return dir}
	posix.close(dir)
	return -1
}

Intent_ID :: distinct [16]u8
Digest :: distinct [32]u8

hex :: proc(bytes: []u8, buffer: []u8) -> string {
	if len(bytes) > len(buffer) / 2 {return ""}
	digits := "0123456789abcdef"
	for byte, i in bytes {
		buffer[i * 2], buffer[i * 2 + 1] = digits[byte >> 4], digits[byte & 15]
	}
	return string(buffer[:len(bytes) * 2])
}

parse_hex :: proc(text: string, bytes: []u8) -> bool {
	if len(text) != len(bytes) * 2 {return false}
	for i in 0..<len(bytes) {
		left := strings.index_byte("0123456789abcdef", text[i * 2])
		right := strings.index_byte("0123456789abcdef", text[i * 2 + 1])
		if left < 0 || right < 0 {return false}
		bytes[i] = u8(left * 16 + right)
	}
	return true
}

@(private)
record_name :: proc(id: Intent_ID, suffix: string, buffer: ^[64]u8) -> cstring {
	buffer^ = {}
	if id == {} || len(suffix) > 30 {return nil}
	local := id
	_ = hex(local[:], buffer[:32])
	copy(buffer[32:], suffix)
	return cstring(&buffer[0])
}

@(private)
record_read :: proc(dir: posix.FD, name: cstring, bytes: []u8) -> bool {
	if name == nil {return false}
	fd := posix.openat(dir, name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return false}
	before, after: posix.stat_t
	ok := posix.fstat(fd, &before) == .OK && before.st_uid == posix.geteuid() && before.st_nlink == 1 &&
	      u32(transmute(posix._mode_t)before.st_mode) == 0o100600 && i64(before.st_size) == i64(len(bytes)) &&
	      no_acl(fd) && transport.read_exact(i32(fd), bytes) == .Ok &&
	      posix.fstatat(dir, name, &after, {.SYMLINK_NOFOLLOW}) == .OK && same_input(before, after)
	closed := posix.close(fd)
	return ok && closed == .OK && posix.fsync(dir) == .OK
}

@(private)
record_write :: proc(dir: posix.FD, name: cstring, bytes: []u8, simulate_sync_failure := false) -> bool {
	if name == nil {return false}
	fd := posix.openat(dir, name, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
	if fd < 0 {return false}
	// Once this entry exists, it stays even when a partial write or sync
	// fails. An incomplete marker therefore cannot permit another dispatch.
	written := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && no_acl(fd)
	at := 0
	for written && at < len(bytes) {
		rest := bytes[at:]
		n := posix.write(fd, raw_data(rest), uint(len(rest)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || n > len(bytes) - at {written = false; break}
		at += int(n)
	}
	full_sync := transmute(posix.FCNTL_Cmd)i32(51)
	synced := written && !simulate_sync_failure && posix.fcntl(fd, full_sync, c.int(0)) == 0
	held, named: posix.stat_t
	identified := synced && posix.fstat(fd, &held) == .OK && held.st_nlink == 1 &&
	              held.st_uid == posix.geteuid() && i64(held.st_size) == i64(len(bytes)) &&
	              posix.fstatat(dir, name, &named, {.SYMLINK_NOFOLLOW}) == .OK && same_input(held, named)
	closed := posix.close(fd)
	return identified && closed == .OK && posix.fsync(dir) == .OK
}

@(private)
key_at :: proc(dir: posix.FD, create: bool, key: ^Digest) -> bool {
	name :: cstring("signing-v1.key")
	if record_read(dir, name, key[:]) {return key^ != {}}
	if !create {return false}
	fresh: Digest
	defer mem.zero_explicit(&fresh, size_of(fresh))
	crypto.rand_bytes(fresh[:])
	if fresh == {} {return false}
	if record_write(dir, name, fresh[:]) {
		key^ = fresh
		return true
	}
	// A concurrent preview may have installed the complete key.
	return record_read(dir, name, key[:]) && key^ != {}
}

@(private)
Marker :: enum u8 {Unknown, Absent, Consumed}

@(private)
marker :: proc(dir: posix.FD, id: Intent_ID) -> Marker {return record_presence(dir, id, ".used")}

@(private)
record_presence :: proc(dir: posix.FD, id: Intent_ID, suffix: string) -> Marker {
	buffer: [64]u8
	name := record_name(id, suffix, &buffer)
	if name == nil {return .Unknown}
	stat: posix.stat_t
	if posix.fstatat(dir, name, &stat, {.SYMLINK_NOFOLLOW}) == .OK {return .Consumed}
	return .Absent if posix.errno() == .ENOENT else .Unknown
}
