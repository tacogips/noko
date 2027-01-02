#+build darwin
package desktoplaunch

import "core:crypto/sha2"
import "core:sys/posix"
import rh "../runhost"

PATH_BYTES :: 1024

Path :: struct {
	bytes: [PATH_BYTES]u8,
	n: u16,
}

path_make :: proc(text: string) -> (p: Path, ok: bool) {
	if len(text) < 2 || !rh.root_spelling_ok(text) {return {}, false}
	p.n = u16(copy(p.bytes[:], text))
	return p, true
}

path_text :: proc(p: ^Path) -> string {
	return string(p.bytes[:p.n]) if int(p.n) < len(p.bytes) else ""
}

Path_Pin :: struct {
	device, inode: u64,
	size: i64,
	mtime, ctime: posix.timespec,
	mode, uid: u32,
	digest: [32]u8,
}

@(private)
Path_Kind :: enum {Executable, Workspace, Private_Home}

@(private)
open_path :: proc(path: string, kind: Path_Kind) -> posix.FD {
	if len(path) < 2 || !rh.root_spelling_ok(path) {return -1}
	dir := posix.open("/", {.DIRECTORY, .CLOEXEC})
	if dir < 0 {return -1}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {continue}
		leaf: [PATH_BYTES]u8
		copy(leaf[:], path[start:i])
		flags := posix.O_Flags{.CLOEXEC, .NOFOLLOW, .NONBLOCK}
		if i != len(path) || kind != .Executable {flags += {.DIRECTORY}}
		next := posix.openat(dir, cstring(&leaf[0]), flags)
		closed := posix.close(dir) == .OK
		if !closed || next < 0 {
			if next >= 0 {_ = posix.close(next)}
			return -1
		}
		dir, start = next, i + 1
	}
	return dir
}

@(private)
pin_of :: proc(s: ^posix.stat_t) -> Path_Pin {
	return {
		device = u64(u32(s.st_dev)), inode = u64(s.st_ino), size = i64(s.st_size),
		mtime = s.st_mtim, ctime = s.st_ctim, mode = u32(transmute(posix._mode_t)s.st_mode), uid = u32(s.st_uid),
	}
}

@(private)
inspect_path :: proc(path: string, kind: Path_Kind) -> (Path_Pin, bool) {
	fd := open_path(path, kind)
	if fd < 0 {return {}, false}
	st: posix.stat_t
	ok := posix.fstat(fd, &st) == .OK
	pin := pin_of(&st)
	uid := u32(posix.geteuid())
	digest: [32]u8
	if kind == .Executable {
		ok = ok && pin.mode & 0o170000 == 0o100000 && pin.mode & 0o100 != 0 &&
			pin.mode & 0o6022 == 0 && (pin.uid == uid || pin.uid == 0) &&
			pin.size > 0 && pin.size <= 1 << 30
		if ok {digest, ok = hash_path(fd, pin.size)}
	} else {
		ok = ok && pin.mode & 0o170000 == 0o040000 && pin.uid == uid &&
			pin.mode & 0o100 != 0 && pin.mode & 0o022 == 0
		if kind == .Private_Home {ok = ok && pin.mode & 0o077 == 0}
	}
	after: posix.stat_t
	ok = ok && posix.fstat(fd, &after) == .OK && pin_of(&after) == pin
	closed := posix.close(fd) == .OK
	if !ok || !closed {return {}, false}
	named := open_path(path, kind)
	if named < 0 {return {}, false}
	ok = posix.fstat(named, &after) == .OK && pin_of(&after) == pin
	closed = posix.close(named) == .OK
	if !ok || !closed {return {}, false}
	pin.digest = digest
	return pin, true
}

@(private)
hash_path :: proc(fd: posix.FD, size: i64) -> (digest: [32]u8, ok: bool) {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	chunk: [65536]u8
	total: i64
	interrupted := 0
	for total < size {
		n := posix.read(fd, raw_data(chunk[:]), uint(min(i64(len(chunk)), size - total)))
		if n < 0 && posix.errno() == .EINTR {
			interrupted += 1
			if interrupted < 32 {continue}
		}
		if n <= 0 {return {}, false}
		total += i64(n)
		sha2.update(&ctx, chunk[:int(n)])
	}
	sha2.final(&ctx, digest[:])
	return digest, true
}
