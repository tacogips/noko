#+build darwin
package webmodel

import "core:strings"
import "core:sys/posix"

@(private)
private_walk :: proc(path: string, final_private: bool) -> i32 {
	if len(path) < 2 || len(path) > 1023 || path[0] != '/' || strings.index_byte(path, 0) >= 0 {return -1}
	flags := posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC}
	fd := i32(posix.open("/", flags))
	if fd < 0 {return -1}
	start := 1
	for i in 1..=len(path) {
		if i < len(path) && path[i] != '/' {continue}
		leaf := path[start:i]
		if len(leaf) == 0 || len(leaf) > 255 || leaf == "." || leaf == ".." {
			_ = posix.close(posix.FD(fd))
			return -1
		}
		name: [256]u8
		copy(name[:], leaf)
		next := i32(posix.openat(posix.FD(fd), cstring(&name[0]), flags))
		closed := posix.close(posix.FD(fd)) == .OK
		if next < 0 {return -1}
		info: posix.stat_t
		valid := closed && posix.fstat(posix.FD(next), &info) == .OK
		owned := info.st_uid == posix.geteuid()
		mode := transmute(u16)info.st_mode
		if final_private && i == len(path) {valid = valid && owned && mode == 0o40700}
		if !valid || (!owned && info.st_uid != 0) || mode & 0o022 != 0 {
			_ = posix.close(posix.FD(next))
			return -1
		}
		fd, start = next, i + 1
	}
	return fd
}

@(private)
private_directory :: proc(path: string) -> bool {
	fd := private_walk(path, true)
	return fd >= 0 && posix.close(posix.FD(fd)) == .OK
}

@(private)
launcher_safe :: proc(path: string) -> bool {
	slash := strings.last_index_byte(path, '/')
	if slash < 1 || slash == len(path) - 1 || len(path) > 1023 || strings.index_byte(path, 0) >= 0 {return false}
	leaf := path[slash+1:]
	if len(leaf) > 255 || leaf == "." || leaf == ".." {return false}
	parent := private_walk(path[:slash], false)
	if parent < 0 {return false}
	name: [256]u8
	copy(name[:], leaf)
	info: posix.stat_t
	checked := posix.fstatat(posix.FD(parent), cstring(&name[0]), &info, {.SYMLINK_NOFOLLOW}) == .OK
	closed := posix.close(posix.FD(parent)) == .OK
	mode := transmute(u16)info.st_mode
	return checked && closed && posix.S_ISREG(info.st_mode) && mode & 0o111 != 0 && mode & 0o022 == 0 &&
	       (info.st_uid == 0 || info.st_uid == posix.geteuid())
}

@(private)
within :: proc(path, dir: string) -> bool {
	return len(path) > len(dir) && strings.has_prefix(path, dir) && path[len(dir)] == '/'
}
