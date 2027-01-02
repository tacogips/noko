#+build darwin
package webhost

// Private state and inventory reads. Every entry below the resolved home is
// opened relative to a trusted descriptor without following links.

import "core:sys/posix"
import "core:time"
import lw "../localweb"

foreign import webhost_libc "system:c"

@(default_calling_convention = "c")
foreign webhost_libc {
	@(private, link_name = "flock")
	wh_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

@(private)
MODE_DIR_PRIVATE :: 0o040700
@(private)
MODE_FILE_PRIVATE :: 0o100600
@(private)
STATE_DIR :: ".noko"
@(private)
APP_DIR :: "nokoapp"
@(private)
STATE_NAME :: "serve-web.json"
@(private)
LOCK_NAME :: "serve-web.lock"

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

when ODIN_TEST {
	// Counts the closes of stages on this thread and reports the close numbered
	// fail_at as failed, after the real close. The zero value fails none.
	Stage_Close_Fault :: struct {
		calls, fail_at: int,
	}
	@(private, thread_local)
	test_stage_close: Stage_Close_Fault
}

// The one close of a stage that is about to be published. Only a true result
// allows the rename. It is never retried: the descriptor is gone either way.
@(private)
close_stage :: proc(fd: i32) -> bool {
	closed := posix.close(posix.FD(fd)) == .OK
	when ODIN_TEST {
		test_stage_close.calls += 1
		if test_stage_close.calls == test_stage_close.fail_at {return false}
	}
	return closed
}

@(private)
entry_ok :: proc(fd: i32, want_mode: u32) -> (size: i64, ok: bool) {
	st: posix.stat_t
	if fd < 0 || posix.fstat(posix.FD(fd), &st) != .OK {return 0, false}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	if mode != want_mode || u32(st.st_uid) != u32(posix.geteuid()) {return 0, false}
	if want_mode == MODE_FILE_PRIVATE && u64(st.st_nlink) != 1 {return 0, false}
	return i64(st.st_size), true
}

// The home directory itself may sit behind a platform alias such as /var, so
// it is resolved once. Nothing below it may be a link.
@(private)
open_home :: proc(home: string) -> i32 {
	if len(home) == 0 || home[0] != '/' || len(home) >= posix.PATH_MAX {return -1}
	path: [posix.PATH_MAX + 1]u8
	copy(path[:], home)
	resolved: [posix.PATH_MAX + 1]u8
	if posix.realpath(cstring(&path[0]), raw_data(resolved[:])) == nil {return -1}
	return i32(posix.open(cstring(&resolved[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
}

// A private child directory. With create a missing one is made with mode 0700.
@(private)
open_dir :: proc(parent: i32, name: string, create: bool) -> i32 {
	cname: [256]u8
	if parent < 0 || len(name) == 0 || len(name) >= len(cname) {return -1}
	copy(cname[:], name)
	made := false
	if create {
		made = posix.mkdirat(posix.FD(parent), cstring(&cname[0]), transmute(posix.mode_t)u16(0o700)) == .OK
		if !made && posix.errno() != .EEXIST {return -1}
	}
	fd := i32(posix.openat(posix.FD(parent), cstring(&cname[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {return -1}
	if made && posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o700)) != .OK {
		close_fd(fd)
		return -1
	}
	if _, ok := entry_ok(fd, MODE_DIR_PRIVATE); !ok {
		close_fd(fd)
		return -1
	}
	return fd
}

// ~/.noko opened privately.
@(private)
open_state_dir :: proc(home: string, create: bool) -> i32 {
	root := open_home(home)
	if root < 0 {return -1}
	defer close_fd(root)
	return open_dir(root, STATE_DIR, create)
}

// The selected inventory scope: the app root, or its profiles/NAME.
@(private)
open_scope :: proc(home, profile: string, create: bool) -> i32 {
	state := open_state_dir(home, create)
	if state < 0 {return -1}
	defer close_fd(state)
	app := open_dir(state, APP_DIR, create)
	if app < 0 || profile == "default" {return app}
	defer close_fd(app)
	profiles := open_dir(app, "profiles", create)
	if profiles < 0 {return -1}
	defer close_fd(profiles)
	return open_dir(profiles, profile, create)
}

@(private)
Scope_Level :: enum u8 {
	App_Root, // profiles/ holds separate scopes
	Profile,
	Workflows, // only an empty editable/ is housekeeping
	Leaf, // must be empty
}

// Account for every entry. Only verified empty housekeeping directories and
// separate profile scopes are excluded. The scan stops at the first other entry.
@(private)
scan :: proc(fd: i32, level: Scope_Level) -> lw.Inventory {
	fresh := i32(posix.openat(posix.FD(fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}, {}))
	if fresh < 0 {return .Unreadable}
	dir := posix.fdopendir(posix.FD(fresh))
	if dir == nil {
		close_fd(fresh)
		return .Unreadable
	}
	defer posix.closedir(dir)
	for {
		posix.set_errno(.NONE)
		item := posix.readdir(dir)
		if item == nil {
			return .Proven_Empty if posix.errno() == .NONE else .Unreadable
		}
		name := string(cstring(rawptr(&item.d_name[0])))
		if name == "." || name == ".." {continue}
		child_level := Scope_Level.Leaf
		switch level {
		case .App_Root, .Profile:
			switch name {
			case "operator", "plugin", "logs", "containers":
			case "workflows": child_level = .Workflows
			case "profiles":
				if level != .App_Root {return .Present}
				separate := open_dir(fd, name, false)
				if separate < 0 {return .Unreadable}
				close_fd(separate)
				continue
			case: return .Present
			}
		case .Workflows:
			if name != "editable" {return .Present}
		case .Leaf:
			return .Present
		}
		child := open_dir(fd, name, false)
		if child < 0 {return .Unreadable}
		found := scan(child, child_level)
		close_fd(child)
		if found != .Proven_Empty {return found}
	}
}

@(private)
read_inventory :: proc(home, profile: string) -> lw.Inventory {
	fd := open_scope(home, profile, false)
	if fd < 0 {return .Unreadable}
	defer close_fd(fd)
	return scan(fd, .App_Root if profile == "default" else .Profile)
}

@(private)
File_State :: enum u8 {
	Missing,
	Unsafe,
	Safe,
}

// Read one private state file into buf. buf must exceed the accepted size.
@(private)
read_private :: proc(dir: i32, name: cstring, buf: []u8) -> (n: int, state: File_State) {
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
	if fd < 0 {
		return 0, .Missing if posix.errno() == .ENOENT else .Unsafe
	}
	defer close_fd(fd)
	size, ok := entry_ok(fd, MODE_FILE_PRIVATE)
	if !ok || size < 0 || size >= i64(len(buf)) {return 0, .Unsafe}
	total := 0
	for total < len(buf) {
		room: int = len(buf) - total
		got := posix.read(posix.FD(fd), raw_data(buf[total:]), uint(room))
		if got < 0 {
			if posix.errno() == .EINTR {continue}
			return 0, .Unsafe
		}
		if got == 0 {break}
		total += int(got)
	}
	if i64(total) != size {return 0, .Unsafe}
	return total, .Safe
}

// Open the private lock file. Lock ownership is acquired separately.
@(private)
open_state_lock :: proc(dir: i32) -> i32 {
	name := cstring(LOCK_NAME)
	fd := i32(posix.openat(posix.FD(dir), name, {.RDWR, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd >= 0 {
		if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {
			close_fd(fd)
			return -1
		}
	} else {
		if posix.errno() != .EEXIST {return -1}
		fd = i32(posix.openat(posix.FD(dir), name, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, {}))
		if fd < 0 {return -1}
	}
	if _, ok := entry_ok(fd, MODE_FILE_PRIVATE); !ok {
		close_fd(fd)
		return -1
	}
	return fd
}

// The exclusive publication lock. Closing the descriptor releases it.
@(private)
lock_state :: proc(dir: i32) -> i32 {
	fd := open_state_lock(dir)
	if fd < 0 {return -1}
	for _ in 0 ..< 1000 {
		if wh_flock(fd, 2 | 4) == 0 {return fd} // LOCK_EX | LOCK_NB
		time.sleep(5 * time.Millisecond)
	}
	close_fd(fd)
	return -1
}

// Atomic publication of the record. An unsafe existing entry is refused.
@(private)
publish :: proc(dir: i32, record: []u8) -> bool {
	lock := lock_state(dir)
	if lock < 0 {return false}
	defer close_fd(lock)
	previous: [lw.RECORD_MAX + 1]u8
	if _, state := read_private(dir, STATE_NAME, previous[:]); state == .Unsafe {return false}
	staging := [?]cstring{".serve-web.0.tmp", ".serve-web.1.tmp", ".serve-web.2.tmp", ".serve-web.3.tmp"}
	// A stage exists only while its publisher holds the lock, so each one found
	// here was abandoned. Anything but our own private file stays untouched and
	// its name is passed over.
	usable: [len(staging)]bool
	for stage, i in staging {usable[i] = recover_stage(dir, stage)}
	for stage, i in staging {
		if !usable[i] {continue}
		fd := i32(posix.openat(posix.FD(dir), stage, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600)))
		if fd < 0 {
			if posix.errno() == .EEXIST {continue}
			return false
		}
		written := posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) == .OK && write_fd(fd, record) && posix.fsync(posix.FD(fd)) == .OK
		closed := close_stage(fd)
		if written && closed && posix.renameat(posix.FD(dir), stage, posix.FD(dir), STATE_NAME) == .OK {
			return true
		}
		_ = posix.unlinkat(posix.FD(dir), stage, {})
		return false
	}
	return false
}

@(private)
write_fd :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left: int = len(data) - done
		wrote := posix.write(posix.FD(fd), raw_data(data[done:]), uint(left))
		if wrote < 0 && posix.errno() == .EINTR {continue}
		if wrote <= 0 {return false}
		done += int(wrote)
	}
	return true
}

// Remove this publication only. False reports a cleanup error.
@(private)
unpublish :: proc(dir: i32, record: []u8) -> bool {
	lock := lock_state(dir)
	if lock < 0 {return false}
	defer close_fd(lock)
	current: [lw.RECORD_MAX + 1]u8
	n, state := read_private(dir, STATE_NAME, current[:])
	if lw.cleanup_decision(state != .Missing, state == .Safe, current[:n], record) == .Remove {
		return posix.unlinkat(posix.FD(dir), STATE_NAME, {}) == .OK
	}
	return true
}
