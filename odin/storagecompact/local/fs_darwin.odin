#+build darwin
// Descriptor observation for `noko storage compact`. Every directory is opened
// component by component from "/" without following links. Nothing here
// creates, writes, renames, removes or changes a permission.
package storagecompact_local

import sc ".."
import "core:strings"
import "core:sys/posix"

foreign import sc_libc "system:c"

@(default_calling_convention = "c")
foreign sc_libc {
	// readdir reports failure only through errno.
	@(private, link_name = "__error")
	sc_errno :: proc() -> ^i32 ---
}

@(private)
MAX_PATH_BYTES :: 4096

@(private)
TYPE_MASK :: u32(0o170000)
@(private)
TYPE_DIRECTORY :: u32(0o040000)
@(private)
TYPE_REGULAR :: u32(0o100000)
@(private)
TYPE_LINK :: u32(0o120000)
@(private)
OTHERS_WRITE :: u32(0o022)
@(private)
STICKY :: u32(0o1000)
@(private)
NOT_PRIVATE :: u32(0o077)

@(private)
Cpath :: struct {
	buf: [MAX_PATH_BYTES]u8,
}

@(private)
cpath :: proc(c: ^Cpath, parts: ..string) -> (cstring, bool) {
	n := 0
	for part in parts {
		if len(part) >= len(c.buf) - n {return nil, false}
		n += copy(c.buf[n:], part)
	}
	c.buf[n] = 0
	return cstring(&c.buf[0]), true
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
nanoseconds :: proc(t: posix.timespec) -> i64 {
	return i64(t.tv_sec) * 1_000_000_000 + i64(t.tv_nsec)
}

@(private)
identity_of :: proc(s: posix.stat_t) -> sc.Identity {
	return sc.Identity{
		dev = u64(u32(s.st_dev)),
		ino = u64(s.st_ino),
		size = u64(max(s.st_size, 0)),
		links = u64(s.st_nlink),
		uid = u32(s.st_uid),
		mode = u32(transmute(posix._mode_t)s.st_mode),
		modified_ns = nanoseconds(s.st_mtim),
		changed_ns = nanoseconds(s.st_ctim),
	}
}

@(private)
stat_fd :: proc(fd: i32) -> (sc.Identity, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {return {}, false}
	return identity_of(s), true
}

// found=false with ok=true means the name does not exist.
@(private)
stat_at :: proc(dir: i32, parts: ..string) -> (id: sc.Identity, found, ok: bool) {
	c: Cpath
	name, fits := cpath(&c, ..parts)
	if !fits {return}
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) == .OK {
		return identity_of(s), true, true
	}
	return {}, false, posix.errno() == .ENOENT
}

@(private)
kind_of :: proc(id: sc.Identity) -> u32 {
	return id.mode & TYPE_MASK
}

@(private)
owned_private :: proc(id: sc.Identity) -> bool {
	return id.uid == u32(posix.geteuid()) && id.mode & NOT_PRIVATE == 0
}

// An ancestor that no other user can replace entries in.
@(private)
trusted_ancestor :: proc(id: sc.Identity) -> bool {
	owned := id.uid == 0 || id.uid == u32(posix.geteuid())
	return owned && (id.mode & OTHERS_WRITE == 0 || id.mode & STICKY != 0)
}

@(private)
open_directory :: proc(parent: i32, name: string) -> i32 {
	c: Cpath
	n, fits := cpath(&c, name)
	if !fits {return -1}
	return i32(posix.openat(posix.FD(parent), n, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
}

// Open an examined directory and confirm it is the same one.
@(private)
open_same :: proc(parent: i32, name: string, seen: sc.Identity) -> (i32, sc.Refusal) {
	fd := open_directory(parent, name)
	if fd < 0 {return -1, .Unsafe}
	now, ok := stat_fd(fd)
	if !ok || now.dev != seen.dev || now.ino != seen.ino {
		close_fd(fd)
		return -1, .Changed
	}
	return fd, .None
}

// Absolute, bounded, without NUL or parent traversal.
@(private)
valid_absolute :: proc(path: string) -> bool {
	if len(path) == 0 || len(path) >= MAX_PATH_BYTES || path[0] != '/' || strings.index_byte(path, 0) >= 0 {
		return false
	}
	rest := path
	for part in strings.split_iterator(&rest, "/") {
		if part == ".." {return false}
	}
	return true
}

// The descriptor of the directory holding the last component of a normalized
// absolute path. Directories whose path is at least `managed` bytes long must be
// private. Shorter ones must only be trusted ancestors. A missing directory
// is reported through `absent`.
@(private)
open_parent :: proc(path: string, managed: int) -> (fd: i32, leaf: string, absent: bool, why: sc.Refusal) {
	if !valid_absolute(path) || len(path) < 2 {return -1, "", false, .Base_Path}
	current := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if current < 0 {return -1, "", false, .Unsafe}
	start := 1
	for {
		end := start
		for end < len(path) && path[end] != '/' {end += 1}
		if end == len(path) {return current, path[start:], false, .None}
		name := path[start:end]
		seen, found, ok := stat_at(current, name)
		next: i32 = -1
		switch {
		case !ok: why = .Unsafe
		case !found: absent = true
		case kind_of(seen) != TYPE_DIRECTORY: why = .Unsafe
		case end >= managed && !owned_private(seen): why = .Unsafe
		case end < managed && !trusted_ancestor(seen): why = .Unsafe
		case: next, why = open_same(current, name, seen)
		}
		close_fd(current)
		if next < 0 {return -1, "", absent, why}
		current = next
		start = end + 1
	}
}

@(private)
parent_length :: proc(path: string) -> int {
	i := strings.last_index_byte(path, '/')
	return max(i, 1)
}

// True only when the file is proven not to exist. A link, an unreadable or a
// wrongly typed component leaves the answer unknown and is not absence.
@(private)
proven_absent :: proc(path: string) -> bool {
	if !valid_absolute(path) {return false}
	current := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	start := 1
	for current >= 0 {
		end := start
		for end < len(path) && path[end] != '/' {end += 1}
		name := path[start:end]
		if name != "" {
			seen, found, ok := stat_at(current, name)
			if !ok || !found {
				close_fd(current)
				return ok
			}
			if end == len(path) || kind_of(seen) != TYPE_DIRECTORY {break}
			next := open_directory(current, name)
			close_fd(current)
			current = next
		}
		if end == len(path) {break}
		start = end + 1
	}
	close_fd(current)
	return false
}

// Any journal that SQLite could replay or that shows another user of the file.
// Only an empty private rollback journal is inert.
@(private)
journals_clean :: proc(dir: i32, leaf: string) -> sc.Refusal {
	for suffix in ([]string{"-wal", "-shm"}) {
		_, found, ok := stat_at(dir, leaf, suffix)
		if !ok {return .Unsafe}
		if found {return .Active_Journal}
	}
	journal, found, ok := stat_at(dir, leaf, "-journal")
	if !ok {return .Unsafe}
	if found && (kind_of(journal) != TYPE_REGULAR || journal.size != 0 || journal.links != 1 || !owned_private(journal)) {
		return .Active_Journal
	}
	return .None
}

@(private)
read_exact :: proc(fd: i32, dst: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(dst) {
		remaining := len(dst) - done
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), uint(remaining))
		if n < 0 {
			if posix.errno() != .EINTR || interrupted >= 16 {return false}
			interrupted += 1
			continue
		}
		if n == 0 {return false}
		done += int(n)
	}
	return true
}
