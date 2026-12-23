#+build darwin
package memoryrecordstore

// Private paths. A root must be canonical and mode 0700. Only the ambient root
// is ever created here.
// Database files are mode 0600 regular files with one link. A cooperating
// owner holds an exclusive lock on the directory for the whole operation.

import "core:c"
import "core:strings"
import "core:sys/posix"
import "core:time"

foreign import rec_libc "system:c"

@(default_calling_convention = "c")
foreign rec_libc {
	@(private, link_name = "flock")
	rec_flock :: proc(fd: i32, op: i32) -> i32 ---
	@(private, link_name = "unlinkat")
	rec_unlinkat :: proc(dir: i32, path: cstring, flags: i32) -> i32 ---
	@(private, link_name = "renameatx_np")
	rec_rename_excl :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
}

@(private)
LOCK_EX_NB :: 2 | 4
@(private)
RENAME_EXCL :: 4
@(private)
LOCK_POLLS :: 500
@(private)
LOCK_WAIT :: 10 * time.Millisecond
@(private)
MAX_PATH :: 1024

@(private)
Identity :: struct {
	device: i32,
	inode:  u64,
}

@(private)
sys_mode :: proc(st: posix.stat_t) -> u32 {
	return u32(transmute(posix._mode_t)st.st_mode)
}

// Open and lock the private root. Aliases and links in any component refuse,
// because the resolved spelling must equal the given spelling.
@(private)
open_root :: proc(root: string) -> (dir: posix.FD, err: Error) {
	if len(root) < 2 || len(root) > MAX_PATH || root[0] != '/' || strings.index_byte(root, 0) >= 0 {
		return -1, .Unsafe
	}
	path: [MAX_PATH + 1]u8
	copy(path[:], root)
	resolved: [4096]u8
	real := posix.realpath(cstring(&path[0]), raw_data(resolved[:]))
	if real == nil || string(real) != root {
		return -1, .Unsafe
	}
	dir = posix.open(cstring(&path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {
		return -1, .Unsafe
	}
	if !private_dir(dir) {
		posix.close(dir)
		return -1, .Unsafe
	}
	if failed := lock_dir(dir); failed != .None {
		posix.close(dir)
		return -1, failed
	}
	return dir, .None
}

@(private)
private_dir :: proc(dir: posix.FD) -> bool {
	st: posix.stat_t
	return posix.fstat(dir, &st) == .OK && sys_mode(st) == 0o040700 && u32(st.st_uid) == u32(posix.geteuid())
}

// Released when the descriptor closes.
@(private)
lock_dir :: proc(dir: posix.FD) -> Error {
	for _ in 0 ..< LOCK_POLLS {
		if rec_flock(i32(dir), LOCK_EX_NB) == 0 {
			return .None
		}
		time.sleep(LOCK_WAIT)
	}
	return .Busy
}

// HOME must be canonical, owned by this user and closed to other writers.
@(private)
open_home :: proc(home: string) -> (dir: posix.FD, err: Error) {
	if len(home) > MAX_PATH {
		return -1, .Unsafe
	}
	path: [MAX_PATH + 1]u8
	copy(path[:], home)
	resolved: [4096]u8
	real := posix.realpath(cstring(&path[0]), raw_data(resolved[:]))
	if real == nil || string(real) != home {
		return -1, .Unsafe
	}
	dir = posix.open(cstring(&path[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {
		return -1, .Unsafe
	}
	// A directory without group or other write bits.
	st: posix.stat_t
	if posix.fstat(dir, &st) != .OK || sys_mode(st) & 0o170022 != 0o040000 || u32(st.st_uid) != u32(posix.geteuid()) {
		posix.close(dir)
		return -1, .Unsafe
	}
	return dir, .None
}

// One ambient component. present is false only for an absent entry that may not
// be created. The mode of an existing directory is never changed.
@(private)
open_component :: proc(parent: posix.FD, part: cstring, create: bool) -> (dir: posix.FD, present: bool, err: Error) {
	made := false
	dir = posix.openat(parent, part, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if dir < 0 {
		if posix.errno() != .ENOENT {
			return -1, false, .Unsafe
		}
		if !create {
			return -1, false, .None
		}
		made = posix.mkdirat(parent, part, transmute(posix.mode_t)u16(0o700)) == .OK
		if !made && posix.errno() != .EEXIST {
			return -1, false, .Io
		}
		dir = posix.openat(parent, part, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
		if dir < 0 {
			return -1, false, .Unsafe
		}
	}
	// The umask may have narrowed a directory that this call made.
	if made && posix.fchmod(dir, transmute(posix.mode_t)u16(0o700)) != .OK {
		posix.close(dir)
		return -1, false, .Io
	}
	if !private_dir(dir) {
		posix.close(dir)
		return -1, false, .Unsafe
	}
	return dir, true, .None
}

// Walk from HOME to the ambient memory directory without following links.
@(private)
open_ambient :: proc(home: string, create: bool) -> (dir: posix.FD, present: bool, err: Error) {
	current := open_home(home) or_return
	for part in AMBIENT_PARTS {
		next, found, failed := open_component(current, part, create)
		posix.close(current)
		if failed != .None || !found {
			return -1, false, failed
		}
		current = next
	}
	return current, true, .None
}

@(private)
Name :: struct {
	buf: [256]u8,
	n:   int,
}

@(private)
name_of :: proc(parts: ..string) -> (out: Name) {
	for p in parts {
		out.n += copy(out.buf[out.n:len(out.buf) - 1], p)
	}
	return out
}

@(private)
name_c :: proc(n: ^Name) -> cstring {
	return cstring(&n.buf[0])
}

// Absent is not an error. Anything that is not a private regular file is.
@(private)
stat_private :: proc(dir: posix.FD, name: ^Name) -> (id: Identity, found: bool, err: Error) {
	st: posix.stat_t
	if posix.fstatat(dir, name_c(name), &st, {.SYMLINK_NOFOLLOW}) != .OK {
		if posix.errno() == .ENOENT {
			return {}, false, .None
		}
		return {}, false, .Io
	}
	if sys_mode(st) != 0o100600 || u32(st.st_uid) != u32(posix.geteuid()) || st.st_nlink != 1 {
		return {}, false, .Unsafe
	}
	return Identity{i32(st.st_dev), u64(st.st_ino)}, true, .None
}

// Write ahead log files never belong here. A rollback journal must be private.
@(private)
check_sidecars :: proc(dir: posix.FD, db: string) -> Error {
	for suffix in ([3]string{"-wal", "-shm", "-journal"}) {
		name := name_of(db, suffix)
		_, found := stat_private(dir, &name) or_return
		if found && suffix != "-journal" {
			return .Foreign
		}
	}
	return .None
}

// Read the fixed header before SQLite can open the file for writing.
@(private)
check_header :: proc(dir: posix.FD, name: ^Name) -> Error {
	fd := posix.openat(dir, name_c(name), {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		return .Io
	}
	defer posix.close(fd)
	header: [100]u8
	done := 0
	for done < len(header) {
		n := posix.read(fd, raw_data(header[done:]), c.size_t(len(header) - done))
		if n < 0 {
			return .Io
		}
		if n == 0 {
			return .Foreign
		}
		done += int(n)
	}
	be32 :: proc(b: []u8) -> u32 {
		return u32(b[0]) << 24 | u32(b[1]) << 16 | u32(b[2]) << 8 | u32(b[3])
	}
	if string(header[:16]) != "SQLite format 3\x00" || header[18] != 1 || header[19] != 1 {
		return .Foreign
	}
	if be32(header[60:64]) != SCHEMA_VERSION || be32(header[68:72]) != APPLICATION_ID {
		return .Foreign
	}
	return .None
}
