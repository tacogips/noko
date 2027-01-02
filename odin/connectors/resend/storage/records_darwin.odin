package resend_storage

import "core:c"
import "core:crypto"
import "core:mem"
import "core:sys/posix"
import "../spec"

Status :: enum u8 {Invalid, Absent, Exists, Durable, Uncertain}

@(private)
RECORD_DIR :: cstring("resend-v1")

// Open the connector's private records under the already checked app root.
open_records :: proc(parent: posix.FD, create := false) -> posix.FD {
	if _, ok := private_dir(parent); !ok {return -1}
	fd := posix.openat(parent, RECORD_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 && create && posix.errno() == .ENOENT {
		made := posix.mkdirat(parent, RECORD_DIR, {.IRUSR, .IWUSR, .IXUSR}) == .OK
		if !made && posix.errno() != .EEXIST {return -1}
		fd = posix.openat(parent, RECORD_DIR, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if fd >= 0 && made && posix.fsync(parent) != .OK {posix.close(fd); return -1}
	}
	if fd < 0 {return -1}
	if _, ok := private_dir(fd); !ok {posix.close(fd); return -1}
	if posix.fsync(parent) != .OK {posix.close(fd); return -1}
	return fd
}

records_live :: proc(parent, records: posix.FD) -> bool {
	want, ok := private_dir(records)
	st: posix.stat_t
	return ok && posix.fstatat(parent, RECORD_DIR, &st, {.SYMLINK_NOFOLLOW}) == .OK &&
		private_mode(&st, 0o700) && posix.S_ISDIR(st.st_mode) && identity(&st) == want
}

// A durable exclusive entry is never reused, including incomplete records.
write_once :: proc(dir: posix.FD, leaf: cstring, bytes: []u8) -> Status {
	if _, ok := private_dir(dir); !ok {return .Invalid}
	fd := posix.openat(dir, leaf, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})
	if fd < 0 {return .Exists if posix.errno() == .EEXIST else .Uncertain}
	full_sync := transmute(posix.FCNTL_Cmd)i32(51)
	complete := posix.fchmod(fd, {.IRUSR, .IWUSR}) == .OK && write_complete(fd, bytes) &&
		posix.fcntl(fd, full_sync, c.int(0)) == 0
	closed := posix.close(fd) == .OK
	if !complete || !closed || fixture_sync_returned_error(leaf) || posix.fsync(dir) != .OK {return .Uncertain}
	return .Durable
}

read_record :: proc(dir: posix.FD, leaf: cstring, limit: int) -> (File, Status) {
	if _, ok := private_dir(dir); !ok {return {}, .Invalid}
	fd := posix.openat(dir, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {return {}, .Absent if posix.errno() == .ENOENT else .Uncertain}
	answer, ok := read_fd(fd, limit)
	latest: posix.stat_t
	same := posix.fstatat(dir, leaf, &latest, {.SYMLINK_NOFOLLOW}) == .OK &&
		identity(&latest) == answer.identity
	closed := posix.close(fd) == .OK
	if !ok || !same || !closed || posix.fsync(dir) != .OK {
		file_destroy(&answer)
		return {}, .Uncertain
	}
	return answer, .Durable
}

signing_key :: proc(dir: posix.FD, create: bool, out: ^[32]u8) -> bool {
	leaf := cstring("key-v1")
	mem.zero_explicit(out, size_of(out^))
	existing, status := read_record(dir, leaf, len(out))
	defer file_destroy(&existing)
	if status == .Durable {
		if len(existing.bytes) != len(out) {return false}
		copy(out[:], existing.bytes)
		return out^ != {}
	}
	if status != .Absent || !create {return false}
	key: [32]u8
	defer mem.zero_explicit(&key, size_of(key))
	crypto.rand_bytes(key[:])
	if key == {} || write_once(dir, leaf, key[:]) != .Durable {return false}
	out^ = key
	return true
}

@(private)
write_complete :: proc(fd: posix.FD, bytes: []u8) -> bool {
	used := 0
	for used < len(bytes) {
		left := bytes[used:]
		n := posix.write(fd, raw_data(left), uint(len(left)))
		if n < 0 && posix.errno() == .EINTR {continue}
		if n <= 0 || int(n) > len(left) {return false}
		used += int(n)
	}
	return true
}


@(private)
fixture_sync_returned_error :: proc(leaf: cstring) -> bool {
 kind, _, _ := spec.split_once(string(leaf), '-')
 when #config(NOKO_RESEND_FIXTURE, false) {
  selected := posix.getenv("NOKO_RESEND_FIXTURE_FAIL_SYNC")
  if selected == nil {return false}
  return string(selected) == kind
 } else {
  _ = kind
  return false
 }
}
