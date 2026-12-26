#+build darwin
package modelconfig_store

// The private models.conf of one user: HOME/.noko/nokoapp/models.conf, mode
// 0600, one link, owned by the user, no ACL. Reads create nothing and never
// repair. A change is published whole: lock, read, apply, render, parse again,
// private sibling, sync, identity recheck, rename, directory sync.
// See docs/migration/noko-model-discovery.md sections 4 and 8.

import "core:mem"
import "core:sys/posix"
import mc ".."
import "../../approot"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	c_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	c_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	c_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "usleep")
	c_usleep :: proc(us: u32) -> i32 ---
}

FILE_NAME :: "models.conf"
LOCK_NAME :: ".models.lock"
STAGE_PREFIX :: ".models."

Status :: enum u8 {
	Ready,
	Absent,
	No_Home,
	Unsafe,
	Busy,
	Corrupt,
	IO,
	Uncertain,
	Refused,
	Memory,
}

Change :: #type proc(ctx: rawptr, current: ^mc.Config) -> (mc.Config, mc.Reason)

// Fault injection exists only in builds that define MODELCONFIG_FAULTS.
FAULTS :: #config(MODELCONFIG_FAULTS, false)

Fault :: enum u8 {
	None,
	Create,
	Write,
	File_Sync,
	Rename,
	Dir_Sync, // after a successful rename
}

when FAULTS {
	@(private)
	fault_next: Fault

	// Arm one failure of the given step; it is consumed when hit.
	inject_fault :: proc(f: Fault) {
		fault_next = f
	}
}

@(private)
fault_hit :: proc(f: Fault) -> bool {
	when FAULTS {
		if fault_next == f {
			fault_next = .None
			return true
		}
	}
	return false
}

@(private)
ENOENT :: 2
@(private)
ENOTDIR :: 20
@(private)
EINTR :: 4
@(private)
LOCK_EX_NB :: 2 | 4
@(private)
LOCK_STEP_US :: 20_000
@(private)
LOCK_STEPS :: 100 // two seconds
// Fresh opens of one read while writers replace the file.
@(private)
READ_ATTEMPTS :: 4

@(private)
acl_free_fd :: proc(fd: i32) -> bool {
	acl := c_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
	if acl == nil {
		return true
	}
	_ = c_acl_free(acl)
	return false
}

// A regular private file of this user with no ACL, whatever its link count.
@(private)
owned_private :: proc(fd: i32) -> (st: posix.stat_t, ok: bool) {
	if posix.fstat(posix.FD(fd), &st) != .OK {
		return st, false
	}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	return st, mode == 0o100600 && st.st_uid == posix.geteuid() && acl_free_fd(fd)
}

// A regular single-link private file of this user with no ACL.
@(private)
private_file :: proc(fd: i32) -> (st: posix.stat_t, ok: bool) {
	st, ok = owned_private(fd)
	return st, ok && st.st_nlink == 1
}

@(private)
open_area :: proc(home: string, create: bool) -> (i32, Status) {
	fd, status := approot.open(home, .App, create)
	switch status {
	case .Ready:
		if !acl_free_fd(fd) {
			posix.close(posix.FD(fd))
			return -1, .Unsafe
		}
		return fd, .Ready
	case .Absent: return -1, .Absent
	case .No_Home: return -1, .No_Home
	case .Unsafe: return -1, .Unsafe
	case .IO: return -1, .IO
	}
	return -1, .IO
}

// Lets a test act between the open of a read and its inspection.
@(private)
Read_Hook :: struct {
	data:   rawptr, // lifetime: owned by the caller of the read, which outlives it
	opened: proc(data: rawptr),
}

// The current config below an opened area. Absent is the empty config. When the
// name holds another regular file after the open (a writer renamed over it),
// the name is opened again, and Busy ends the attempts.
@(private)
read_config :: proc(dir: i32, a: mem.Allocator, hook := Read_Hook{}) -> (mc.Config, Status) {
	for _ in 0 ..< READ_ATTEMPTS {
		fd := i32(posix.openat(posix.FD(dir), FILE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if fd < 0 {
			if c_errno()^ == ENOENT {
				return {}, .Absent
			}
			return {}, .Unsafe
		}
		if hook.opened != nil {
			hook.opened(hook.data)
		}
		config, status, replaced := read_opened(dir, fd, a)
		posix.close(posix.FD(fd))
		if !replaced {
			return config, status
		}
	}
	return {}, .Busy
}

// Inspect and parse the opened file. replaced asks for a fresh open.
@(private)
read_opened :: proc(dir, fd: i32, a: mem.Allocator) -> (config: mc.Config, status: Status, replaced: bool) {
	st, ok := owned_private(fd)
	if !ok {
		return {}, .Unsafe, false
	}
	if st.st_nlink > 1 {
		return {}, .Unsafe, false
	}
	// A single link need not be this name: the file may have been moved aside.
	named: posix.stat_t
	if posix.fstatat(posix.FD(dir), FILE_NAME, &named, {.SYMLINK_NOFOLLOW}) != .OK ||
	   u32(transmute(posix._mode_t)named.st_mode) & 0o170000 != 0o100000 {
		return {}, .Unsafe, false
	}
	if !same_inode(st, named) {
		// Another regular file holds the name: admit that one afresh.
		return {}, .Busy, true
	}
	if st.st_nlink != 1 {
		return {}, .Unsafe, false
	}
	if st.st_size < 0 || st.st_size > mc.MAX_FILE_BYTES {
		return {}, .Corrupt, false
	}
	data, err := make([]u8, int(st.st_size) + 1, a)
	if err != nil {
		return {}, .Memory, false
	}
	got := 0
	for got < len(data) {
		left := len(data) - got
		n := posix.read(posix.FD(fd), raw_data(data[got:]), uint(left))
		if n == 0 {
			break
		}
		if n < 0 {
			if c_errno()^ == EINTR {
				continue
			}
			return {}, .IO, false
		}
		got += int(n)
	}
	if got != int(st.st_size) {
		return {}, .IO, false
	}
	parsed, why := mc.parse(data[:got], a)
	switch why {
	case .None: return parsed, .Ready, false
	case .Memory: return {}, .Memory, false
	case .Corrupt, .Too_Large, .Bad_Model, .Empty, .Too_Many, .Bad_Default, .Exhausted:
	}
	return {}, .Corrupt, false
}

// No entry at all at the file's path. An unsafe HOME then holds no config, so
// a command with its own explicit location is unaffected. Nothing is read.
@(private)
nothing_there :: proc(home: string) -> bool {
	buf: [approot.MAX_PATH]u8
	area, ok := approot.locate(home, .App, buf[:])
	if !ok {
		return false
	}
	file: [approot.MAX_PATH + len(FILE_NAME) + 2]u8
	n := copy(file[:], area)
	n += copy(file[n:], "/")
	copy(file[n:], FILE_NAME)
	st: posix.stat_t
	if posix.lstat(cstring(&file[0]), &st) == .OK {
		return false
	}
	e := c_errno()^
	return e == ENOENT || e == ENOTDIR
}

// Strings live in `a`, which the caller makes an arena. A missing file or
// directory is Absent with the empty config. Nothing is created.
load :: proc(home: string, a: mem.Allocator) -> (mc.Config, Status) {
	return load_hooked(home, {}, a)
}

@(private)
load_hooked :: proc(home: string, hook: Read_Hook, a: mem.Allocator) -> (mc.Config, Status) {
	dir, status := open_area(home, false)
	if status == .Unsafe && nothing_there(home) {
		return {}, .Absent
	}
	if status != .Ready {
		return {}, status
	}
	defer posix.close(posix.FD(dir))
	return read_config(dir, a, hook)
}

@(private)
take_lock :: proc(dir: i32) -> (i32, Status) {
	fd := i32(posix.openat(posix.FD(dir), LOCK_NAME, {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {
		return -1, .Unsafe
	}
	_ = posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600))
	if _, ok := private_file(fd); !ok {
		posix.close(posix.FD(fd))
		return -1, .Unsafe
	}
	for _ in 0 ..< LOCK_STEPS {
		if c_flock(fd, LOCK_EX_NB) == 0 {
			return fd, .Ready
		}
		_ = c_usleep(LOCK_STEP_US)
	}
	posix.close(posix.FD(fd))
	return -1, .Busy
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(left))
		if n < 0 {
			if c_errno()^ == EINTR {
				continue
			}
			return false
		}
		done += int(n)
	}
	return true
}

@(private)
stage_sequence: u32

// Name of a stage file: .models.<pid>.<sequence>, NUL terminated.
@(private)
stage_name :: proc(buf: ^[64]u8, sequence: u32) -> cstring {
	n := copy(buf[:], STAGE_PREFIX)
	put :: proc(buf: []u8, v: u32) -> int {
		tmp: [10]u8
		i, x := len(tmp), v
		for {
			i -= 1
			tmp[i] = '0' + u8(x % 10)
			x /= 10
			if x == 0 {
				break
			}
		}
		return copy(buf, tmp[i:])
	}
	n += put(buf[n:], u32(posix.getpid()))
	buf[n] = '.'
	n += 1
	n += put(buf[n:], sequence)
	buf[n] = 0
	return cstring(&buf[0])
}

// Same directory and same file, not a swapped path.
@(private)
same_inode :: proc(a, b: posix.stat_t) -> bool {
	return a.st_dev == b.st_dev && a.st_ino == b.st_ino
}

@(private)
publish :: proc(home: string, dir: i32, data: []u8) -> Status {
	name_buf: [64]u8
	name: cstring
	fd: i32 = -1
	for _ in 0 ..< 8 {
		stage_sequence += 1
		name = stage_name(&name_buf, stage_sequence)
		if fault_hit(.Create) {
			return .IO
		}
		fd = i32(posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {
			break
		}
		if posix.errno() != .EEXIST {
			return .IO
		}
	}
	if fd < 0 {
		return .IO
	}
	defer posix.close(posix.FD(fd))
	staged := true
	defer if staged {
		_ = posix.unlinkat(posix.FD(dir), name, {})
	}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {
		return .IO
	}
	if _, ok := private_file(fd); !ok {
		return .Unsafe
	}
	if fault_hit(.Write) {
		_ = write_all(fd, data[:len(data) / 2])
		return .IO
	}
	if !write_all(fd, data) {
		return .IO
	}
	// F_FULLFSYNC
	if fault_hit(.File_Sync) || posix.fsync(posix.FD(fd)) != .OK || posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) != 0 {
		return .IO
	}
	// Recheck: the area is still the pinned one and the stage still ours.
	again, status := open_area(home, false)
	if status != .Ready {
		return .Unsafe
	}
	defer posix.close(posix.FD(again))
	pinned, now: posix.stat_t
	if posix.fstat(posix.FD(dir), &pinned) != .OK || posix.fstat(posix.FD(again), &now) != .OK || !same_inode(pinned, now) {
		return .Unsafe
	}
	mine, ok := private_file(fd)
	named: posix.stat_t
	if !ok || posix.fstatat(posix.FD(dir), name, &named, {.SYMLINK_NOFOLLOW}) != .OK || !same_inode(mine, named) || named.st_size != posix.off_t(len(data)) {
		return .Unsafe
	}
	if fault_hit(.Rename) || posix.renameat(posix.FD(dir), name, posix.FD(dir), FILE_NAME) != .OK {
		return .IO
	}
	staged = false
	if fault_hit(.Dir_Sync) || posix.fsync(posix.FD(dir)) != .OK {
		return .Uncertain
	}
	return .Ready
}

// Apply one change under the lock. Refused carries the reason of the change and
// leaves the bytes as they were. Any other failure before the rename does too.
update :: proc(home: string, change: Change, ctx: rawptr, a: mem.Allocator) -> (mc.Config, Status, mc.Reason) {
	dir, status := open_area(home, true)
	if status != .Ready {
		return {}, status, .None
	}
	defer posix.close(posix.FD(dir))
	lock, locked := take_lock(dir)
	if locked != .Ready {
		return {}, locked, .None
	}
	defer posix.close(posix.FD(lock))
	current, read := read_config(dir, a)
	if read != .Ready && read != .Absent {
		return {}, read, .None
	}
	next, why := change(ctx, &current)
	if why != .None {
		return current, .Refused, why
	}
	data, rendered := mc.render(&next, a)
	if rendered != .None {
		return current, .Refused, rendered
	}
	// The published bytes must read back.
	if _, back := mc.parse(data, a); back != .None {
		return current, .Refused, back
	}
	if published := publish(home, dir, data); published != .Ready {
		return next, published, .None
	}
	return next, .Ready, .None
}
