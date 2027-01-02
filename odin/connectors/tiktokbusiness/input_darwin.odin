#+build darwin
package tiktokbusiness

import "core:mem"
import "core:strings"
import "core:sys/posix"
import spec "spec"
import store "../intentstore"

@(private)
open_input :: proc(root: posix.FD, path: string) -> posix.FD {
	if !input_path(path) || !store.private_directory(root) {return -1}
	dir, rest := root, path
	for {
		part, slash, tail := strings.partition(rest, "/")
		if len(part) > 255 {
			if dir != root {posix.close(dir)}
			return -1
		}
		name: [256]u8
		copy(name[:], part)
		flags: posix.O_Flags = {.NOFOLLOW, .NONBLOCK, .CLOEXEC}
		if slash != "" {flags += {.DIRECTORY}}
		next := posix.openat(dir, cstring(&name[0]), flags)
		closed := dir == root || posix.close(dir) == .OK
		if next < 0 {return -1}
		if !closed || slash != "" && !store.private_directory(next) {posix.close(next); return -1}
		if slash == "" {return next}
		dir, rest = next, tail
	}
}

// The returned exact-size bytes belong to the supplied allocator.
read_private :: proc(root: posix.FD, path: string, a: mem.Allocator) -> ([]u8, bool) {
	fd := open_input(root, path)
	if fd < 0 {return nil, false}
	before: posix.stat_t
	if !store.private_input_stat(fd, &before) || before.st_size < 1 || before.st_size > spec.INPUT_LIMIT {
		posix.close(fd)
		return nil, false
	}
	bytes, failure := make([]u8, int(before.st_size), a)
	if failure != nil {posix.close(fd); return nil, false}
	n := 0
	for n < len(bytes) {
		left := len(bytes)-n
		read := posix.read(fd, raw_data(bytes[n:]), uint(left))
		if read < 0 && posix.errno() == .EINTR {continue}
		if read <= 0 {break}
		n += int(read)
	}
	after: posix.stat_t
	stable := store.private_input_stat(fd, &after) &&
		before.st_dev == after.st_dev && before.st_ino == after.st_ino && before.st_size == after.st_size &&
		before.st_mtim == after.st_mtim && before.st_ctim == after.st_ctim
	closed := posix.close(fd) == .OK
	if !stable || !closed || n != len(bytes) {delete(bytes, a); return nil, false}
	return bytes, true
}
