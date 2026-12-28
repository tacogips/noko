#+build darwin
// Pinned read-only directory access. Links below a root are refused.
package nodecataloglocal

import nc ".."
import "core:slice"
import "core:strings"
import "core:sys/posix"

MAX_FILE_BYTES :: 1 << 20
MAX_TOTAL_BYTES :: 16 << 20
MAX_ENTRIES :: 1024

@(private)
cstr :: proc(s: string) -> (cstring, bool) {
	if strings.index_byte(s, 0) >= 0 {
		return nil, false
	}
	out, err := strings.clone_to_cstring(s, context.temp_allocator)
	return out, err == nil
}

@(private)
open_error :: proc() -> (present: bool, err: nc.Error) {
	#partial switch posix.errno() {
	case .ENOENT: return false, .None
	case .ELOOP, .ENOTDIR: return false, .Unsafe_Path
	}
	return false, .Io
}

// Open a root named by the caller or by validated registry configuration.
@(private)
open_root :: proc(path: string, follow: bool) -> (fd: posix.FD, present: bool, err: nc.Error) {
	name, ok := cstr(path)
	if !ok {
		return -1, false, .Unsafe_Path
	}
	flags := posix.O_Flags{.DIRECTORY, .CLOEXEC}
	if !follow {
		flags += {.NOFOLLOW}
	}
	fd = posix.open(name, flags)
	if fd < 0 {
		present, err = open_error()
		return -1, present, err
	}
	return fd, true, .None
}

@(private)
open_dir :: proc(parent: posix.FD, name: string) -> (fd: posix.FD, present: bool, err: nc.Error) {
	child, ok := cstr(name)
	if !ok || name == "" || name == "." || name == ".." || strings.index_byte(name, '/') >= 0 {
		return -1, false, .Unsafe_Path
	}
	fd = posix.openat(parent, child, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		present, err = open_error()
		return -1, present, err
	}
	return fd, true, .None
}

// Walk fixed components. Only genuine absence is reported as not present.
@(private)
open_chain :: proc(root: posix.FD, names: []string) -> (fd: posix.FD, present: bool, err: nc.Error) {
	fd = posix.openat(root, ".", {.DIRECTORY, .CLOEXEC})
	if fd < 0 {
		return -1, false, .Io
	}
	for name in names {
		next_fd, found, failure := open_dir(fd, name)
		posix.close(fd)
		if failure != .None || !found {
			return -1, false, failure
		}
		fd = next_fd
	}
	return fd, true, .None
}

@(private)
stat_name :: proc(dir: posix.FD, name: string) -> (st: posix.stat_t, present: bool, err: nc.Error) {
	child, ok := cstr(name)
	if !ok {
		return {}, false, .Unsafe_Path
	}
	if posix.fstatat(dir, child, &st, {.SYMLINK_NOFOLLOW}) != .OK {
		present, err = open_error()
		return {}, present, err
	}
	return st, true, .None
}

// Sorted entry names, without the two dot entries. A name or list that cannot
// be stored is Out_Of_Memory, never a shorter list.
@(private)
list_dir :: proc(dir: posix.FD) -> (names: []string, err: nc.Error) {
	copy_fd := posix.openat(dir, ".", {.DIRECTORY, .CLOEXEC})
	if copy_fd < 0 {
		return nil, .Io
	}
	stream := posix.fdopendir(copy_fd)
	if stream == nil {
		posix.close(copy_fd)
		return nil, .Io
	}
	defer posix.closedir(stream)
	out := make([dynamic]string)
	for {
		posix.set_errno(.NONE)
		entry := posix.readdir(stream)
		if entry == nil {
			if posix.errno() != .NONE {
				return nil, .Io
			}
			break
		}
		name := string(cstring(raw_data(entry.d_name[:])))
		if name == "." || name == ".." {
			continue
		}
		if len(out) >= MAX_ENTRIES {
			return nil, .Limit
		}
		owned, clone_error := strings.clone(name)
		if clone_error != nil {
			return nil, .Out_Of_Memory
		}
		if _, append_error := append(&out, owned); append_error != nil {
			return nil, .Out_Of_Memory
		}
	}
	slice.sort(out[:])
	return out[:], .None
}

@(private)
same_file :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size
}

// Read one regular file whole. A change of identity or size during the read
// is an error. `total` carries the aggregate budget of one request.
// The buffer and the returned string that borrows it belong to
// context.allocator. `load` sets a request arena there, so neither success nor
// failure frees them here.
@(private)
read_file :: proc(dir: posix.FD, name: string, total: ^int, limit := MAX_FILE_BYTES, identity: ^posix.stat_t = nil) -> (data: string, present: bool, err: nc.Error) {
	child, ok := cstr(name)
	if !ok || strings.index_byte(name, '/') >= 0 {
		return "", false, .Unsafe_Path
	}
	fd := posix.openat(dir, child, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		present, err = open_error()
		return "", present, err
	}
	defer posix.close(fd)
	first: posix.stat_t
	if posix.fstat(fd, &first) != .OK {
		return "", false, .Io
	}
	if !posix.S_ISREG(first.st_mode) {
		return "", false, .Unsafe_Path
	}
	size := int(first.st_size)
	if size < 0 || size > limit || size > MAX_TOTAL_BYTES - total^ {
		return "", false, .Limit
	}
	total^ += size
	// One spare byte detects growth.
	buf := make([]u8, size + 1)
	used := 0
	for used < len(buf) {
		// Subtract as int. A uint() context would type len(buf) as uint.
		remaining: int = len(buf) - used
		n := posix.read(fd, raw_data(buf[used:]), uint(remaining))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			return "", false, .Io
		}
		if n == 0 {
			break
		}
		used += int(n)
	}
	named, still, failure := stat_name(dir, name)
	after: posix.stat_t
	if used != size || failure != .None || !still || posix.fstat(fd, &after) != .OK ||
	   !same_file(first, after) || !same_file(first, named) {
		return "", false, .Io
	}
	if identity != nil {identity^ = first}
	return string(buf[:size]), true, .None
}
