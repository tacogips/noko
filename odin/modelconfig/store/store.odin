#+build darwin
package modelconfig_store

// The private models.conf of one user: HOME/.noko/nokoapp/models.conf, mode
// 0600, one link, owned by the user, no ACL. Reads create nothing and never
// repair. A change is published whole: lock, read, apply, render, parse again,
// private sibling, sync, identity recheck, rename, directory sync.
// See docs/migration/noko-model-discovery.md sections 4 and 8.

import "core:mem"
import "core:sync"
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

// Which descriptor a close or an ACL lookup is about.
@(private)
Handle :: enum u8 {
	Area, // the directory as opened for admission, and as reopened before a rename
	Input, // the config file being read
	Lock,
	Stage, // the stage as created and written
	Inspect, // the written stage, opened again before the rename
	Directory, // the area an update or a read holds, released last
}

// Replaces one system call in a test. A nil procedure is the real call.
@(private)
Host :: struct {
	data:     rawptr, // lifetime: owned by the caller of the operation, which outlives it
	close:    proc(data: rawptr, fd: i32, handle: Handle) -> bool,
	acl:      proc(data: rawptr, fd: i32, handle: Handle) -> (acl: rawptr, err: i32),
	acl_free: proc(data: rawptr, acl: rawptr),
	read:     proc(data: rawptr, fd: i32, bytes: []u8) -> (n: int, err: i32),
}

// One close. It is never retried: the descriptor is gone either way.
@(private)
close_fd :: proc(host: Host, fd: i32, handle: Handle) -> bool {
	if host.close != nil {return host.close(host.data, fd, handle)}
	return posix.close(posix.FD(fd)) == .OK
}

@(private)
ENOENT :: 2
@(private)
ENOTDIR :: 20
@(private)
EINTR :: 4
// Interrupted reads or writes accepted in a row. Progress starts the count anew.
@(private)
TRANSFER_RETRIES :: 16
@(private)
LOCK_EX_NB :: 2 | 4
@(private)
LOCK_STEP_US :: 20_000
@(private)
LOCK_STEPS :: 100 // two seconds
// Fresh opens of one read while writers replace the file.
@(private)
READ_ATTEMPTS :: 4

// No extended ACL. ENOENT is the only proof of absence: any other failed lookup
// is refused. A returned ACL is freed once.
@(private)
no_acl :: proc(host: Host, fd: i32, handle: Handle) -> bool {
	acl: rawptr
	err: i32
	if host.acl != nil {
		acl, err = host.acl(host.data, fd, handle)
	} else {
		acl = c_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
		if acl == nil {
			err = c_errno()^
		}
	}
	if acl == nil {
		return err == ENOENT
	}
	if host.acl_free != nil {
		host.acl_free(host.data, acl)
	} else {
		_ = c_acl_free(acl)
	}
	return false
}

// A regular private file of this user with no ACL, whatever its link count.
@(private)
owned_private :: proc(fd: i32, host: Host, handle: Handle) -> (st: posix.stat_t, ok: bool) {
	if posix.fstat(posix.FD(fd), &st) != .OK {
		return st, false
	}
	mode := u32(transmute(posix._mode_t)st.st_mode)
	return st, mode == 0o100600 && st.st_uid == posix.geteuid() && no_acl(host, fd, handle)
}

// A regular single-link private file of this user with no ACL.
@(private)
private_file :: proc(fd: i32, host: Host, handle: Handle) -> (st: posix.stat_t, ok: bool) {
	st, ok = owned_private(fd, host, handle)
	return st, ok && st.st_nlink == 1
}

@(private)
open_area :: proc(home: string, create: bool, host: Host) -> (i32, Status) {
	fd, status := approot.open(home, .App, create)
	switch status {
	case .Ready:
		if !no_acl(host, fd, .Area) {
			_ = close_fd(host, fd, .Area) // the refusal stands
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
	host:   Host,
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
		config, status, replaced := read_opened(dir, fd, a, hook.host)
		// A failed close stops a read that would otherwise be used or repeated.
		if !close_fd(hook.host, fd, .Input) && (replaced || status == .Ready) {
			return {}, .IO
		}
		if !replaced {
			return config, status
		}
	}
	return {}, .Busy
}

// Inspect and parse the opened file. replaced asks for a fresh open.
@(private)
read_opened :: proc(dir, fd: i32, a: mem.Allocator, host: Host) -> (config: mc.Config, status: Status, replaced: bool) {
	st, ok := owned_private(fd, host, .Input)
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
	got, interruptions := 0, 0
	for got < len(data) {
		rest := data[got:]
		n: int
		failed: i32
		if host.read != nil {
			n, failed = host.read(host.data, fd, rest)
		} else {
			n = int(posix.read(posix.FD(fd), raw_data(rest), uint(len(rest))))
			if n < 0 {
				failed = c_errno()^
			}
		}
		if n == 0 {
			break
		}
		if n < 0 && failed == EINTR && interruptions < TRANSFER_RETRIES {
			interruptions += 1
			continue
		}
		if n < 0 || n > len(rest) {
			return {}, .IO, false
		}
		got += n
		interruptions = 0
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
	dir, status := open_area(home, false, hook.host)
	if status == .Unsafe && nothing_there(home) {
		return {}, .Absent
	}
	if status != .Ready {
		return {}, status
	}
	config, result := read_config(dir, a, hook)
	// A read that cannot give its area back is not handed out. Any other
	// outcome keeps its own status.
	if !close_fd(hook.host, dir, .Directory) && result == .Ready {
		return {}, .IO
	}
	return config, result
}

// Points where a test can act inside one update.
@(private)
Update_Step :: enum u8 {
	Lock_Opened, // the lock file is open and not yet locked
	Staged, // the stage is created and checked, nothing is written
	Synced, // the stage is written and synced, the last inspection comes next
}

@(private)
Update_Hook :: struct {
	data:  rawptr, // lifetime: owned by the caller of the update, which outlives the call
	// name is the lock or stage name, valid only during the call.
	call:  proc(data: rawptr, step: Update_Step, name: cstring),
	// Replaces one stage write in a test. A nil procedure is the real call.
	write: proc(data: rawptr, fd: i32, bytes: []u8) -> (n: int, err: i32),
	host:  Host,
}

@(private)
reach :: proc(hook: Update_Hook, step: Update_Step, name: cstring) {
	if hook.call != nil {
		hook.call(hook.data, step, name)
	}
}

// Does the name, without following a link, still hold the file of fd? This
// covers substitutions visible now. It cannot make a later rename or unlink
// conditional on the inode.
@(private)
names_held :: proc(dir: i32, name: cstring, fd: i32) -> bool {
	held, named: posix.stat_t
	return(
		posix.fstat(posix.FD(fd), &held) == .OK &&
		posix.fstatat(posix.FD(dir), name, &named, {.SYMLINK_NOFOLLOW}) == .OK &&
		same_inode(held, named) \
	)
}

// The locked descriptor is still the private file that other writers will open.
@(private)
lock_held :: proc(dir, fd: i32, host: Host) -> bool {
	_, ok := private_file(fd, host, .Lock)
	return ok && names_held(dir, LOCK_NAME, fd)
}

// Only a lock file that this call creates gets its mode set. An existing one is
// admitted as it is, so a link to another file is refused unchanged.
@(private)
open_lock :: proc(dir: i32, host: Host) -> (i32, Status) {
	flags := posix.O_Flags{.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}
	mode := transmute(posix.mode_t)u16(0o600)
	fd := i32(posix.openat(posix.FD(dir), LOCK_NAME, flags + {.CREAT, .EXCL}, mode))
	if fd >= 0 {
		// The umask may have cleared bits of the new file.
		if posix.fchmod(posix.FD(fd), mode) != .OK {
			_ = close_fd(host, fd, .Lock) // the refusal stands
			return -1, .IO
		}
	} else {
		if posix.errno() != .EEXIST {
			return -1, .Unsafe
		}
		fd = i32(posix.openat(posix.FD(dir), LOCK_NAME, flags))
		if fd < 0 {
			return -1, .Unsafe
		}
	}
	if _, ok := private_file(fd, host, .Lock); !ok {
		_ = close_fd(host, fd, .Lock)
		return -1, .Unsafe
	}
	return fd, .Ready
}

@(private)
take_lock :: proc(dir: i32, hook := Update_Hook{}) -> (i32, Status) {
	fd, opened := open_lock(dir, hook.host)
	if opened != .Ready {
		return -1, opened
	}
	reach(hook, .Lock_Opened, LOCK_NAME)
	for _ in 0 ..< LOCK_STEPS {
		if c_flock(fd, LOCK_EX_NB) == 0 {
			// A lock on a file that lost its name excludes nobody.
			if !lock_held(dir, fd, hook.host) {
				_ = close_fd(hook.host, fd, .Lock)
				return -1, .Unsafe
			}
			return fd, .Ready
		}
		_ = c_usleep(LOCK_STEP_US)
	}
	_ = close_fd(hook.host, fd, .Lock)
	return -1, .Busy
}

// Short positive transfers continue and an interrupted write is repeated, at
// most TRANSFER_RETRIES times in a row. A write that makes no progress fails:
// the lock is held here.
@(private)
write_all :: proc(fd: i32, data: []u8, hook := Update_Hook{}) -> bool {
	done, interruptions := 0, 0
	for done < len(data) {
		rest := data[done:]
		n: int
		err: i32
		if hook.write != nil {
			n, err = hook.write(hook.data, fd, rest)
		} else {
			n = int(posix.write(posix.FD(fd), raw_data(rest), uint(len(rest))))
			if n < 0 {
				err = c_errno()^
			}
		}
		if n < 0 && err == EINTR && interruptions < TRANSFER_RETRIES {
			interruptions += 1
			continue
		}
		if n <= 0 || n > len(rest) {
			return false
		}
		done += n
		interruptions = 0
	}
	return true
}

// Shared by every home of the process: each attempt takes its own number.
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

// The name still holds the stage, under this one name only.
@(private)
holds_stage :: proc(dir: i32, name: cstring, staged: posix.stat_t) -> (named: posix.stat_t, ok: bool) {
	ok = posix.fstatat(posix.FD(dir), name, &named, {.SYMLINK_NOFOLLOW}) == .OK && same_inode(staged, named) && named.st_nlink == 1
	return
}

// The last look at the written stage, through a new descriptor because an ACL
// can be read from nothing else. staged and size are what was written.
@(private)
inspect_stage :: proc(dir: i32, name: cstring, staged: posix.stat_t, size: int, host: Host) -> Status {
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		return .Unsafe
	}
	status := Status.Ready
	if st, ok := private_file(fd, host, .Inspect); !ok || !same_inode(staged, st) || st.st_size != posix.off_t(size) {
		status = .Unsafe
	}
	// A refusal keeps its own status.
	if !close_fd(host, fd, .Inspect) && status == .Ready {
		status = .IO
	}
	return status
}

@(private)
publish :: proc(home: string, dir, lock: i32, data: []u8, hook := Update_Hook{}) -> Status {
	name_buf: [64]u8
	name: cstring
	fd: i32 = -1
	for _ in 0 ..< 8 {
		name = stage_name(&name_buf, sync.atomic_add(&stage_sequence, 1) + 1)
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
	// Which file the name must still hold before it is renamed or removed.
	staged: posix.stat_t
	identified := posix.fstat(posix.FD(fd), &staged) == .OK
	open := true
	published := false
	defer {
		if open {_ = close_fd(hook.host, fd, .Stage)} // a refusal keeps its status
		// Another file under the stage name, or a stage given a second name, is
		// left alone, and a moved stage is not looked for.
		if !published && identified {
			if _, ok := holds_stage(dir, name, staged); ok {
				_ = posix.unlinkat(posix.FD(dir), name, {})
			}
		}
	}
	if !identified || posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {
		return .IO
	}
	if _, ok := private_file(fd, hook.host, .Stage); !ok {
		return .Unsafe
	}
	reach(hook, .Staged, name)
	if fault_hit(.Write) {
		_ = write_all(fd, data[:len(data) / 2])
		return .IO
	}
	if !write_all(fd, data, hook) {
		return .IO
	}
	// F_FULLFSYNC
	if fault_hit(.File_Sync) || posix.fsync(posix.FD(fd)) != .OK || posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) != 0 {
		return .IO
	}
	reach(hook, .Synced, name)
	// A close that reports an error may have lost bytes, so it stops the rename.
	open = false
	if !close_fd(hook.host, fd, .Stage) {
		return .IO
	}
	// Recheck: the area is still the pinned one and the stage still ours.
	again, status := open_area(home, false, hook.host)
	if status != .Ready {
		return .Unsafe
	}
	pinned, now: posix.stat_t
	same_area := posix.fstat(posix.FD(dir), &pinned) == .OK && posix.fstat(posix.FD(again), &now) == .OK && same_inode(pinned, now)
	// The identity verdict outranks a failed close: a substituted area is Unsafe.
	closed := close_fd(hook.host, again, .Area)
	if !same_area {
		return .Unsafe
	}
	if !closed {
		return .IO
	}
	// Privacy is judged after the writer is closed and the area proven, so that
	// nothing done before this look can reach the rename unseen.
	if inspected := inspect_stage(dir, name, staged, len(data), hook.host); inspected != .Ready {
		return inspected
	}
	named, held := holds_stage(dir, name, staged)
	if !held || u32(transmute(posix._mode_t)named.st_mode) != 0o100600 || named.st_uid != posix.geteuid() || named.st_size != posix.off_t(len(data)) {
		return .Unsafe
	}
	// Another writer may hold a lock on a new file under the lock's name.
	if !lock_held(dir, lock, hook.host) {
		return .Unsafe
	}
	if fault_hit(.Rename) || posix.renameat(posix.FD(dir), name, posix.FD(dir), FILE_NAME) != .OK {
		return .IO
	}
	published = true
	if fault_hit(.Dir_Sync) || posix.fsync(posix.FD(dir)) != .OK {
		return .Uncertain
	}
	return .Ready
}

// Apply one change under the lock. Refused carries the reason of the change and
// leaves the bytes as they were. Any other failure before the rename does too.
// A release that fails after publication is Uncertain.
update :: proc(home: string, change: Change, ctx: rawptr, a: mem.Allocator) -> (mc.Config, Status, mc.Reason) {
	return update_hooked(home, change, ctx, {}, a)
}

@(private)
update_hooked :: proc(home: string, change: Change, ctx: rawptr, hook: Update_Hook, a: mem.Allocator) -> (mc.Config, Status, mc.Reason) {
	dir, status := open_area(home, true, hook.host)
	if status != .Ready {
		return {}, status, .None
	}
	config, result, why := update_locked(home, dir, change, ctx, hook, a)
	// A refusal keeps its own status.
	if !close_fd(hook.host, dir, .Directory) && result == .Ready {
		result = .Uncertain
	}
	return config, result, why
}

// Take the lock of an opened area, hold it through the directory sync and
// release it once.
@(private)
update_locked :: proc(home: string, dir: i32, change: Change, ctx: rawptr, hook: Update_Hook, a: mem.Allocator) -> (mc.Config, Status, mc.Reason) {
	lock, locked := take_lock(dir, hook)
	if locked != .Ready {
		return {}, locked, .None
	}
	config, status, why := apply_locked(home, dir, lock, change, ctx, hook, a)
	if !close_fd(hook.host, lock, .Lock) && status == .Ready {
		status = .Uncertain
	}
	return config, status, why
}

// Read, apply, render and publish while the caller holds the lock.
@(private)
apply_locked :: proc(home: string, dir, lock: i32, change: Change, ctx: rawptr, hook: Update_Hook, a: mem.Allocator) -> (mc.Config, Status, mc.Reason) {
	current, read := read_config(dir, a, {host = hook.host})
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
	if published := publish(home, dir, lock, data, hook); published != .Ready {
		return next, published, .None
	}
	return next, .Ready, .None
}
