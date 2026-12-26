#+build darwin
package eventstore

// Private Darwin descriptor primitives. Every directory is entered with
// no-follow, directory-only, close-on-exec opens. Nothing here follows a link,
// repairs a path or creates anything outside the names the callers pass.

import "core:sys/posix"
import "core:time"

foreign import ev_libc "system:c"

@(default_calling_convention = "c")
foreign ev_libc {
	@(private, link_name = "__error")
	ev_errno :: proc() -> ^i32 ---
	@(private, link_name = "openat")
	ev_openat :: proc(dir: i32, path: cstring, flags: i32, #c_vararg args: ..any) -> i32 ---
	@(private, link_name = "read")
	ev_read :: proc(fd: i32, buf: rawptr, n: int) -> int ---
	@(private, link_name = "write")
	ev_write :: proc(fd: i32, buf: rawptr, n: int) -> int ---
	@(private, link_name = "fsync")
	ev_fsync :: proc(fd: i32) -> i32 ---
	@(private, link_name = "fcntl")
	ev_fcntl :: proc(fd: i32, cmd: i32, #c_vararg args: ..any) -> i32 ---
	@(private, link_name = "flock")
	ev_flock :: proc(fd: i32, op: i32) -> i32 ---
	@(private, link_name = "linkat")
	ev_linkat :: proc(from_dir: i32, from: cstring, to_dir: i32, to: cstring, flags: i32) -> i32 ---
	@(private, link_name = "unlinkat")
	ev_unlinkat :: proc(dir: i32, path: cstring, flags: i32) -> i32 ---
	@(private, link_name = "mkdirat")
	ev_mkdirat :: proc(dir: i32, path: cstring, mode: u16) -> i32 ---
	@(private, link_name = "fchmod")
	ev_fchmod :: proc(fd: i32, mode: u16) -> i32 ---
	@(private, link_name = "close")
	ev_close :: proc(fd: i32) -> i32 ---
	@(private, link_name = "_exit")
	ev_exit :: proc(code: i32) ---
}

@(private)
O_RDONLY :: 0x0
@(private)
O_WRONLY :: 0x1
@(private)
O_RDWR :: 0x2
@(private)
O_NONBLOCK :: 0x4
@(private)
O_NOFOLLOW :: 0x100
@(private)
O_CREAT :: 0x200
@(private)
O_EXCL :: 0x800
@(private)
O_DIRECTORY :: 0x100000
@(private)
O_CLOEXEC :: 0x1000000
@(private)
LOCK_SH :: 1
@(private)
LOCK_EX :: 2
@(private)
LOCK_NB :: 4
@(private)
F_FULLFSYNC :: 51
@(private)
AT_REMOVEDIR :: 0x80
@(private)
ENOENT :: 2
@(private)
EINTR :: 4
@(private)
EEXIST :: 17

@(private)
PATH_MAX :: 1024
@(private)
COMPONENT_MAX :: 255
@(private)
LOCK_POLLS :: 20
@(private)
LOCK_WAIT :: 25 * time.Millisecond

@(private)
Identity :: struct {
	dev, ino: u64,
}

@(private)
close_fd :: proc(fd: ^i32) {
	if fd^ >= 0 {
		ev_close(fd^)
		fd^ = -1
	}
}

// Absolute, bounded, no empty, dot or dot-dot component and no NUL.
@(private)
path_ok :: proc(path: string) -> bool {
	if len(path) < 2 || len(path) > PATH_MAX - 16 || path[0] != '/' || path[len(path) - 1] == '/' {
		return false
	}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {
			if path[i] == 0 {
				return false
			}
			continue
		}
		comp := path[start:i]
		start = i + 1
		if len(comp) == 0 || len(comp) > COMPONENT_MAX || comp == "." || comp == ".." {
			return false
		}
	}
	return true
}

@(private)
dir_allowed :: proc(s: posix.stat_t, final: bool) -> bool {
	if !posix.S_ISDIR(s.st_mode) {
		return false
	}
	mode := transmute(u16)s.st_mode
	owned := s.st_uid == posix.geteuid()
	if final {
		return owned && mode & 0o7777 == 0o700
	}
	return (owned || s.st_uid == 0) && mode & 0o022 == 0
}

@(private)
Walk_Result :: enum u8 {
	Ok,
	Missing,
	Unsafe,
}

// Walks an absolute path from "/" and returns the pinned final directory.
@(private)
walk_dir :: proc(path: string) -> (fd: i32, id: Identity, res: Walk_Result) {
	if !path_ok(path) {
		return -1, {}, .Unsafe
	}
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if cur < 0 {
		return -1, {}, .Unsafe
	}
	start := 1
	for i in 1 ..= len(path) {
		if i != len(path) && path[i] != '/' {
			continue
		}
		name: [COMPONENT_MAX + 1]u8
		copy(name[:], path[start:i])
		start = i + 1
		next := ev_openat(cur, cstring(&name[0]), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
		err := ev_errno()^
		ev_close(cur)
		if next < 0 {
			if err == ENOENT {
				return -1, {}, .Missing
			}
			return -1, {}, .Unsafe
		}
		s: posix.stat_t
		if posix.fstat(posix.FD(next), &s) != .OK || !dir_allowed(s, i == len(path)) {
			ev_close(next)
			return -1, {}, .Unsafe
		}
		if i == len(path) {
			return next, Identity{u64(s.st_dev), u64(s.st_ino)}, .Ok
		}
		cur = next
	}
	return -1, {}, .Unsafe
}

// Regular, owned, private, single-link file check on an open descriptor.
@(private)
private_file_ok :: proc(fd: i32) -> (size: i64, id: Identity, ok: bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {
		return 0, {}, false
	}
	mode := transmute(u16)s.st_mode
	if !posix.S_ISREG(s.st_mode) || s.st_uid != posix.geteuid() || mode & 0o7777 != 0o600 || s.st_nlink != 1 || s.st_size < 0 {
		return 0, {}, false
	}
	return i64(s.st_size), Identity{u64(s.st_dev), u64(s.st_ino)}, true
}

@(private)
Leaf :: struct {
	buf: [COMPONENT_MAX + 1]u8,
}

@(private)
leaf_of :: proc(l: ^Leaf, name: string) -> cstring {
	l.buf = {}
	copy(l.buf[:COMPONENT_MAX], name)
	return cstring(&l.buf[0])
}

// Opens an existing private regular leaf below dir. Returns the errno on failure.
@(private)
open_leaf :: proc(dir: i32, name: string, flags: i32) -> (fd: i32, err: i32) {
	l: Leaf
	fd = ev_openat(dir, leaf_of(&l, name), flags | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
	if fd < 0 {
		return -1, ev_errno()^
	}
	return fd, 0
}

// Exclusive creation with mode 0600 forced after the fact against the umask.
@(private)
create_leaf :: proc(dir: i32, name: string) -> (fd: i32, ok: bool) {
	l: Leaf
	fd = ev_openat(dir, leaf_of(&l, name), O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, i32(0o600))
	if fd < 0 {
		return -1, false
	}
	if ev_fchmod(fd, 0o600) != 0 {
		ev_close(fd)
		return -1, false
	}
	return fd, true
}

// All bytes or false. Interrupted calls retry a bounded number of times.
@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(data) {
		n := ev_write(fd, raw_data(data[done:]), len(data) - done)
		if n < 0 {
			if ev_errno()^ == EINTR && interrupted < 64 {
				interrupted += 1
				continue
			}
			return false
		}
		if n == 0 || n > len(data) - done {
			return false
		}
		done += n
	}
	return true
}

// Reads at most len(buf) bytes to end of file. too_big is set when more data
// remains.
@(private)
read_all :: proc(fd: i32, buf: []u8) -> (n: int, too_big: bool, ok: bool) {
	interrupted := 0
	for {
		if n == len(buf) {
			probe: [1]u8
			r := ev_read(fd, &probe[0], 1)
			if r < 0 && ev_errno()^ == EINTR && interrupted < 64 {
				interrupted += 1
				continue
			}
			if r < 0 {
				return n, false, false
			}
			return n, r > 0, true
		}
		r := ev_read(fd, raw_data(buf[n:]), len(buf) - n)
		if r < 0 {
			if ev_errno()^ == EINTR && interrupted < 64 {
				interrupted += 1
				continue
			}
			return n, false, false
		}
		if r == 0 {
			return n, false, true
		}
		n += r
	}
}

// Full flush to stable storage, falling back to fsync where unsupported.
@(private)
sync_fd :: proc(fd: i32) -> bool {
	if ev_fcntl(fd, F_FULLFSYNC) == 0 {
		return true
	}
	return ev_fsync(fd) == 0
}

when ODIN_TEST {
	// Tests run this after each refused lock attempt, before the wait for the
	// next one. No product build has it.
	// lifetime: set and cleared by one test, which runs on one test thread.
	test_lock_refused: proc()
}

// Bounded non-blocking advisory lock. Contention is Busy, never a wait without
// end. A budgeted wait also stops for cancellation and then for expiry, before
// and after every attempt, whether or not the attempt got the lock. The caller
// closes fd on every error, which releases a lock taken too late.
@(private)
lock_fd :: proc(fd: i32, exclusive: bool, budget := Budget{}) -> Error {
	op: i32 = (LOCK_EX if exclusive else LOCK_SH) | LOCK_NB
	for poll in 0 ..< LOCK_POLLS {
		if e := read_halted(budget); e != .None {
			return e
		}
		locked := ev_flock(fd, op) == 0
		errno: i32 = 0 if locked else ev_errno()^
		when ODIN_TEST {
			if !locked && test_lock_refused != nil {
				test_lock_refused()
			}
		}
		if e := read_halted(budget); e != .None {
			return e
		}
		if locked {
			return .None
		}
		if errno == EINTR || poll == LOCK_POLLS - 1 {
			continue
		}
		wait := LOCK_WAIT
		if budget.limit_ns > 0 {
			left := time.Duration(budget.limit_ns) - time.tick_since(budget.start)
			wait = clamp(left, 0, LOCK_WAIT)
		}
		time.sleep(wait)
	}
	return .Busy
}

@(private)
leaf_exists :: proc(dir: i32, name: string) -> (exists: bool, ok: bool) {
	l: Leaf
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), leaf_of(&l, name), &s, {.SYMLINK_NOFOLLOW}) == .OK {
		return true, true
	}
	if ev_errno()^ == ENOENT {
		return false, true
	}
	return false, false
}

// True when every entry name is in the allowed list. An empty list means the
// directory must be empty.
@(private)
dir_clean :: proc(fd: i32, allowed: []string) -> (empty: bool, ok: bool) {
	dup := posix.dup(posix.FD(fd))
	if dup < 0 {
		return false, false
	}
	dir := posix.fdopendir(dup)
	if dir == nil {
		posix.close(dup)
		return false, false
	}
	defer _ = posix.closedir(dir)
	posix.rewinddir(dir)
	for {
		ev_errno()^ = 0
		item := posix.readdir(dir)
		if item == nil {
			return ev_errno()^ == 0, ev_errno()^ == 0
		}
		leaf := string(cstring(rawptr(&item.d_name[0])))
		if leaf == "." || leaf == ".." {
			continue
		}
		known := false
		for name in allowed {
			if leaf == name {
				known = true
			}
		}
		if !known {
			return false, true
		}
	}
}
