#+build darwin
package gcsweep_remove

// The per-session execution locks of the run host. Every member of a family is
// held before anything of the family is read for deletion. Lock files are never
// unlinked.

import sc "../../sessioncli"
import gsl "../local"
import "core:mem"
import "core:strings"
import "core:sys/posix"

foreign import gcrm_libc "system:c"

@(default_calling_convention = "c")
foreign gcrm_libc {
	@(private, link_name = "__error")
	gcrm_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	gcrm_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
ENOENT :: i32(2)
@(private)
EINTR :: i32(4)
@(private)
EEXIST :: i32(17)
@(private)
ENFILE :: i32(23)
@(private)
EMFILE :: i32(24)
@(private)
EWOULDBLOCK :: i32(35)
@(private)
LOCK_EX_NB :: i32(2 | 4)

@(private)
Lock_State :: enum u8 {
	Failed,
	Held,
	Busy,
}

// The held locks of one family. `fds` is owned by the allocator given to
// `lock_family`; the descriptors are closed by `unlock_family`.
@(private)
Locks :: struct {
	fds:   []i32,
	count: int,
}

@(private)
unlock_family :: proc(locks: ^Locks) {
	for i in 0 ..< locks.count {gsl.close_fd(locks.fds[i])}
	locks.count = 0
}

// `parent/name` as an owned directory without group or other bits, created if
// it is missing. Negative on any other shape.
@(private)
private_child :: proc(parent: i32, name: cstring) -> i32 {
	if posix.mkdirat(posix.FD(parent), name, transmute(posix.mode_t)u16(0o700)) != .OK && gcrm_errno()^ != EEXIST {
		return -1
	}
	fd := i32(posix.openat(posix.FD(parent), name, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return -1}
	s, ok := gsl.stat_fd(fd)
	if !ok || gsl.kind_of(s) != .Directory || s.mode & 0o077 != 0 || s.uid != u32(posix.geteuid()) {
		gsl.close_fd(fd)
		return -1
	}
	return fd
}

// Take the lock of one session without blocking. The open file must still be the
// one the name denotes, or two owners could hold different inodes.
@(private)
lock_one :: proc(directory: i32, leaf: cstring) -> (fd: i32, state: Lock_State) {
	fd = i32(posix.openat(posix.FD(directory), leaf, {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {
		code := gcrm_errno()^
		return -1, .Busy if code == EMFILE || code == ENFILE else .Failed
	}
	if gcrm_flock(fd, LOCK_EX_NB) != 0 {
		code := gcrm_errno()^
		gsl.close_fd(fd)
		return -1, .Busy if code == EWOULDBLOCK else .Failed
	}
	held, held_ok := gsl.stat_fd(fd)
	named, named_code := gsl.stat_at(directory, string(leaf))
	if !held_ok || named_code != 0 || gsl.kind_of(named) != .Regular || held.dev != named.dev || held.ino != named.ino {
		gsl.close_fd(fd)
		return -1, .Busy
	}
	return fd, .Held
}

// Lock every member in the order of `ids` below the database directory. On any
// refusal what was taken is released.
@(private)
lock_family :: proc(database_dir: i32, ids: []string, allocator: mem.Allocator) -> (locks: Locks, state: Lock_State) {
	noko := private_child(database_dir, ".noko")
	if noko < 0 {return {}, .Failed}
	defer gsl.close_fd(noko)
	directory := private_child(noko, "session-locks")
	if directory < 0 {return {}, .Failed}
	defer gsl.close_fd(directory)
	fds, err := make([]i32, len(ids), allocator)
	if err != nil {return {}, .Failed}
	held := Locks{fds = fds}
	for id in ids {
		if !sc.session_id_ok(id) {
			unlock_family(&held)
			return {}, .Failed
		}
		name, name_err := strings.concatenate({id, ".lock"}, allocator)
		leaf, leaf_err := strings.clone_to_cstring(name, allocator)
		if name_err != nil || leaf_err != nil {
			unlock_family(&held)
			return {}, .Failed
		}
		fd, taken := lock_one(directory, leaf)
		if taken != .Held {
			unlock_family(&held)
			return {}, taken
		}
		held.fds[held.count] = fd
		held.count += 1
	}
	return held, .Held
}
