package delegatestore

// Run and host locks on the store folder (design section 9). A probe changes
// nothing; "cannot tell" is never read as "free". The kernel drops a lock when
// its process dies.

import "core:sys/posix"
import "core:time"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "flock")
	flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private) LOCK_SH :: i32(1)
@(private) LOCK_EX :: i32(2)
@(private) LOCK_NB :: i32(4)
@(private) ATTEMPTS :: 40
@(private) RETRY :: 5 * time.Millisecond

HOST_LOCK :: "host.lock"

Lock_State :: enum u8 {
	Free,
	Held,
	Failed,
}

Lock :: struct {
	fd:     i32,
	dir_fd: i32, // borrowed, open for as long as the lock
	name:   [64]u8, // NUL-terminated leaf, inside the struct
	keep:   bool, // leave the file on release
	held:   bool,
}

// run-ID.lock, written into buffer.
run_lock_name :: proc(buffer: ^[64]u8, id: string) -> (name: string, ok: bool) {
	PREFIX :: "run-"
	SUFFIX :: ".lock"
	if len(id) == 0 || len(PREFIX) + len(id) + len(SUFFIX) >= len(buffer) {return "", false}
	for c in transmute([]u8)id {
		if c == '/' || c == 0 {return "", false}
	}
	n := copy(buffer[:], PREFIX)
	n += copy(buffer[n:], id)
	n += copy(buffer[n:], SUFFIX)
	buffer[n] = 0
	return string(buffer[:n]), true
}

@(private)
leaf_of :: proc(buffer: ^[64]u8, name: string) -> (cstring, bool) {
	if len(name) == 0 || len(name) >= len(buffer) {return "", false}
	// name may already point into buffer.
	copy(buffer[:], name)
	buffer[len(name)] = 0
	return cstring(raw_data(buffer[:])), true
}

@(private)
open_retry :: proc(dir_fd: i32, name: cstring, flags: posix.O_Flags) -> (posix.FD, posix.Errno) {
	for {
		fd := posix.openat(posix.FD(dir_fd), name, flags, {.IRUSR, .IWUSR})
		if fd >= 0 {return fd, .NONE}
		if e := posix.errno(); e != .EINTR {return -1, e}
	}
}

@(private)
flock_retry :: proc(fd: posix.FD, operation: i32) -> (ok: bool, busy: bool) {
	for {
		if flock(i32(fd), operation) == 0 {return true, false}
		e := posix.errno()
		if e == .EINTR {continue}
		return false, e == .EWOULDBLOCK
	}
}

@(private)
owned_regular :: proc(fd: posix.FD) -> (posix.stat_t, bool) {
	st: posix.stat_t
	if posix.fstat(fd, &st) != .OK {return st, false}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	return st, mode & 0o170000 == 0o100000 && st.st_uid == posix.geteuid()
}

// Never creates, writes or removes a file.
lock_probe :: proc(dir_fd: i32, name: string) -> Lock_State {
	buffer: [64]u8
	leaf, ok := leaf_of(&buffer, name)
	if !ok {return .Failed}
	fd, e := open_retry(dir_fd, leaf, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if fd < 0 {
		return e == .ENOENT ? .Free : .Failed
	}
	defer posix.close(fd)
	if _, good := owned_regular(fd); !good {return .Failed}
	got, busy := flock_retry(fd, LOCK_SH | LOCK_NB)
	if got {return .Free}
	return busy ? .Held : .Failed
}

// .Free means the lock was acquired.
lock_acquire :: proc(l: ^Lock, dir_fd: i32, name: string, keep: bool) -> Lock_State {
	l^ = {}
	buffer: [64]u8
	leaf, ok := leaf_of(&buffer, name)
	if !ok {return .Failed}
	for attempt in 0 ..< ATTEMPTS {
		if attempt > 0 {time.sleep(RETRY)}
		fd, _ := open_retry(dir_fd, leaf, {.RDWR, .CREAT, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if fd < 0 {return .Failed}
		opened, good := owned_regular(fd)
		if !good {
			_ = posix.close(fd)
			return .Failed
		}
		got, busy := flock_retry(fd, LOCK_EX | LOCK_NB)
		if !got {
			_ = posix.close(fd)
			if !busy {return .Failed}
			continue
		}
		// The last holder may have removed the file meanwhile.
		linked: posix.stat_t
		if posix.fstatat(posix.FD(dir_fd), leaf, &linked, {.SYMLINK_NOFOLLOW}) != .OK ||
		   opened.st_ino != linked.st_ino || opened.st_dev != linked.st_dev {
			_ = posix.close(fd)
			continue
		}
		l.fd, l.dir_fd, l.name, l.keep, l.held = i32(fd), dir_fd, buffer, keep, true
		return .Free
	}
	return .Held
}

lock_release :: proc(l: ^Lock) {
	if !l.held {return}
	if !l.keep {
		_ = posix.unlinkat(posix.FD(l.dir_fd), cstring(raw_data(l.name[:])), {})
	}
	_ = posix.close(posix.FD(l.fd))
	l^ = {}
}
