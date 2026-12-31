#+build darwin
package appservice

import "core:crypto"
import "core:sys/posix"

@(private)
APP_LOCK :: cstring("app.lock")
@(private)
OPEN_LOCK :: cstring("open.lock")
@(private)
READY_FILE :: cstring("app.ready")
@(private)
OPEN_FILE :: cstring("app.open")
@(private)
PROCESS_FILE :: cstring("app.processing")
@(private)
REPLY_FILE :: cstring("app.reply")

@(private)
File_State :: enum {Unsafe, Missing, Private}

@(private)
private_file :: proc(st: ^posix.stat_t) -> bool {
	return u32(transmute(posix._mode_t)st.st_mode) == 0o100600 &&
		st.st_uid == posix.geteuid() && st.st_nlink == 1
}

@(private)
same_inode :: proc(a, b: ^posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

@(private)
file_at :: proc(dir: posix.FD, name: cstring, st: ^posix.stat_t) -> File_State {
	if posix.fstatat(dir, name, st, {.SYMLINK_NOFOLLOW}) != .OK {
		return .Missing if posix.errno() == .ENOENT else .Unsafe
	}
	return .Private if private_file(st) else .Unsafe
}

@(private)
checked_file :: proc(dir: posix.FD, name: cstring, fd: posix.FD, st: ^posix.stat_t) -> bool {
	named: posix.stat_t
	return posix.fstat(fd, st) == .OK && private_file(st) &&
		file_at(dir, name, &named) == .Private && same_inode(st, &named)
}

@(private)
open_lock :: proc(dir: posix.FD, name: cstring) -> posix.FD {
	fd := posix.openat(dir, name, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 && posix.errno() == .ENOENT {
		fd = posix.openat(dir, name, {.RDWR, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
		if fd >= 0 && posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) != .OK {
			_ = posix.close(fd)
			return -1
		}
		if fd < 0 && posix.errno() == .EEXIST {
			fd = posix.openat(dir, name, {.RDWR, .CLOEXEC, .NOFOLLOW, .NONBLOCK})
		}
	}
	if fd < 0 {return -1}
	st: posix.stat_t
	if checked_file(dir, name, fd, &st) {return fd}
	_ = posix.close(fd)
	return -1
}

@(private)
read_record :: proc(dir: posix.FD, name: cstring, image: []u8) -> File_State {
	fd := posix.openat(dir, name, {.CLOEXEC, .NOFOLLOW, .NONBLOCK})
	if fd < 0 {return .Missing if posix.errno() == .ENOENT else .Unsafe}
	st: posix.stat_t
	ok := checked_file(dir, name, fd, &st) && st.st_size == posix.off_t(len(image))
	total := 0
	for _ in 0 ..< len(image) + 32 {
		if !ok || total == len(image) {break}
		n := posix.read(fd, raw_data(image[total:]), uint(len(image)) - uint(total))
		if n > 0 {total += int(n)}
		else if n == 0 || posix.errno() != .EINTR {break}
	}
	after: posix.stat_t
	ok = ok && total == len(image) && checked_file(dir, name, fd, &after) &&
		after.st_size == st.st_size && after.st_ctim == st.st_ctim && after.st_mtim == st.st_mtim
	closed := posix.close(fd) == .OK
	return .Private if ok && closed else .Unsafe
}

@(private)
sync_record :: proc(fd: posix.FD) -> bool {
	for _ in 0 ..< 32 {
		if posix.fsync(fd) == .OK {return true}
		if posix.errno() != .EINTR {return false}
	}
	return false
}

@(private)
retire_record :: proc(dir: posix.FD, name: cstring) -> bool {
	st: posix.stat_t
	switch file_at(dir, name, &st) {
	case .Missing: return true
	case .Unsafe: return false
	case .Private: return posix.unlinkat(dir, name, {}) == .OK && sync_record(dir)
	}
	return false
}

@(private)
publish_record :: proc(dir: posix.FD, name: cstring, image: []u8) -> bool {
	bytes: [16]u8
	crypto.rand_bytes(bytes[:])
	temp: [len(".app.tmp.") + 32 + 1]u8
	n := copy(temp[:], ".app.tmp.")
	hex := "0123456789abcdef"
	for b in bytes {
		temp[n], temp[n+1] = hex[b >> 4], hex[b & 15]
		n += 2
	}
	path := cstring(&temp[0])
	fd := posix.openat(dir, path, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW, .NONBLOCK}, transmute(posix.mode_t)u16(0o600))
	if fd < 0 {return false}
	moved := false
	defer {if !moved {_ = retire_record(dir, path)}}
	ok := posix.fchmod(fd, transmute(posix.mode_t)u16(0o600)) == .OK
	total := 0
	for _ in 0 ..< len(image) + 32 {
		if !ok || total == len(image) {break}
		w := posix.write(fd, raw_data(image[total:]), uint(len(image)) - uint(total))
		if w > 0 {total += int(w)}
		else if w == 0 || posix.errno() != .EINTR {break}
	}
	st: posix.stat_t
	ok = ok && total == len(image) && checked_file(dir, path, fd, &st) && sync_record(fd)
	closed := posix.close(fd) == .OK
	if !ok || !closed || file_at(dir, name, &st) == .Unsafe {return false}
	moved = log_renameat(i32(dir), path, i32(dir), name) == 0
	return moved && sync_record(dir)
}
