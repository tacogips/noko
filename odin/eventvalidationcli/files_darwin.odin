#+build darwin
package eventvalidationcli

// Descriptor walks without following links. Every read is bounded and nothing
// is created.

import "core:c"
import "core:sys/posix"
import es "../eventschedules"

foreign import evv_system "system:System"
foreign evv_system {
	@(link_name = "__error")
	evv_errno :: proc "c" () -> ^i32 ---
}

@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
MAX_PATH :: 1024
@(private)
MAX_FILE :: 1 << 20

@(private)
Found :: enum u8 {
	Ok,
	Absent,
	Unsafe,
	Too_Large,
	Out_Of_Memory,
}

// Ancestors belong to the caller or to root and are not writable by others.
@(private)
ancestor_safe :: proc(st: posix.stat_t) -> bool {
	if !posix.S_ISDIR(st.st_mode) {
		return false
	}
	mode := transmute(u16)st.st_mode
	return (st.st_uid == posix.geteuid() || st.st_uid == 0) && mode & 0o022 == 0
}

// The returned descriptor belongs to the caller. Every component including
// the last one must pass ancestor_safe.
@(private)
open_directory :: proc(path: string) -> (fd: i32, found: Found) {
	if len(path) == 0 || len(path) > MAX_PATH || path[0] != '/' {
		return -1, .Unsafe
	}
	current := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if current < 0 {
		return -1, .Unsafe
	}
	start := 1
	for i in 1 ..= len(path) {
		if i < len(path) && path[i] != '/' {
			if path[i] == 0 {
				_ = posix.close(posix.FD(current))
				return -1, .Unsafe
			}
			continue
		}
		part := path[start:i]
		start = i + 1
		if part == "" || part == "." {
			continue
		}
		if part == ".." || len(part) > 255 {
			_ = posix.close(posix.FD(current))
			return -1, .Unsafe
		}
		name: [256]u8
		copy(name[:], part)
		following := i32(posix.openat(posix.FD(current), cstring(&name[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
		why := evv_errno()^
		_ = posix.close(posix.FD(current))
		if following < 0 {
			return -1, .Absent if why == ENOENT else .Unsafe
		}
		current = following
		st: posix.stat_t
		if posix.fstat(posix.FD(current), &st) != .OK || !ancestor_safe(st) {
			_ = posix.close(posix.FD(current))
			return -1, .Unsafe
		}
	}
	return current, .Ok
}

@(private)
meta_of :: proc(st: posix.stat_t) -> es.File_Meta {
	return es.File_Meta {
		is_dir = posix.S_ISDIR(st.st_mode),
		is_regular = posix.S_ISREG(st.st_mode),
		owner = u32(st.st_uid),
		caller = u32(posix.geteuid()),
		mode = u32(transmute(u16)st.st_mode) & 0o7777,
		links = u64(st.st_nlink),
	}
}

// One private regular single link file below dir. The bytes belong to the
// caller. Growth, short reads and a replaced entry are refused.
@(private)
read_private :: proc(dir: i32, name: cstring, allocator := context.allocator) -> (data: []u8, found: Found) {
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC, .NOCTTY}, {}))
	if fd < 0 {
		return nil, .Absent if evv_errno()^ == ENOENT else .Unsafe
	}
	defer _ = posix.close(posix.FD(fd))
	before: posix.stat_t
	if posix.fstat(posix.FD(fd), &before) != .OK || !es.file_admitted(meta_of(before)) {
		return nil, .Unsafe
	}
	size := i64(before.st_size)
	if size < 0 {
		return nil, .Unsafe
	}
	if size > MAX_FILE {
		return nil, .Too_Large
	}
	bytes, err := make([]u8, int(size), allocator)
	if err != nil {
		return nil, .Out_Of_Memory
	}
	ok := false
	defer if !ok {
		delete(bytes, allocator)
	}
	done, interrupted := 0, 0
	for {
		probe: [1]u8
		full := done == len(bytes)
		into := raw_data(probe[:]) if full else raw_data(bytes[done:])
		want := 1
		if !full {
			want = len(bytes) - done
		}
		n := posix.read(posix.FD(fd), into, c.size_t(want))
		if n < 0 {
			if evv_errno()^ != EINTR || interrupted >= 64 {
				return nil, .Unsafe
			}
			interrupted += 1
			continue
		}
		if full {
			if n != 0 {
				return nil, .Unsafe
			}
			break
		}
		if n == 0 {
			return nil, .Unsafe
		}
		done += int(n)
	}
	after, named: posix.stat_t
	if posix.fstat(posix.FD(fd), &after) != .OK || posix.fstatat(posix.FD(dir), name, &named, {.SYMLINK_NOFOLLOW}) != .OK {
		return nil, .Unsafe
	}
	if after.st_size != before.st_size || named.st_dev != before.st_dev || named.st_ino != before.st_ino {
		return nil, .Unsafe
	}
	ok = true
	return bytes, .Ok
}

Identity :: struct {
	device, inode: u64,
}

@(private)
identity_of :: proc(fd: i32) -> (Identity, bool) {
	st: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK {
		return {}, false
	}
	return Identity{u64(st.st_dev), u64(st.st_ino)}, true
}
