#+build darwin
package topicjobs_store

import "core:crypto"
import "core:mem"
import "core:mem/virtual"
import "core:sys/posix"
import jobs ".."
import ts "../../topics/store"
import rx "../../renameexcl"

foreign import libc "system:c"
@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error") errno :: proc() -> ^i32 ---
	@(private, link_name = "flock") flock :: proc(fd, flags: i32) -> i32 ---
	@(private, link_name = "acl_get_fd_np") get_acl :: proc(fd, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free") free_acl :: proc(acl: rawptr) -> i32 ---
}

@(private) CHILD :: "topic-jobs"
@(private) IMAGE :: "image"
@(private) LOCK :: "lock"
@(private) ENOENT :: 2
@(private) EINTR :: 4
@(private) EEXIST :: 17
@(private) EWOULDBLOCK :: 35

@(private)
Transaction :: struct {
	owner, directory, lock: i32,
	header: Header,
	original: posix.stat_t,
	child: cstring,
	fresh: bool,
}

@(private)
identity :: proc(info: ^posix.stat_t) -> Identity {
	return {u64(u32(info.st_dev)), u64(info.st_ino)}
}

@(private)
fd_identity :: proc(fd: i32) -> (Identity, bool) {
	info: posix.stat_t
	if posix.fstat(posix.FD(fd), &info) != .OK {return {}, false}
	return identity(&info), true
}

@(private)
same :: proc(a, b: ^posix.stat_t) -> bool {
	return identity(a) == identity(b) && a.st_size == b.st_size && a.st_mode == b.st_mode &&
	       a.st_uid == b.st_uid && a.st_nlink == b.st_nlink && a.st_mtim == b.st_mtim && a.st_ctim == b.st_ctim
}

@(private)
close_fd :: proc(fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

@(private)
no_acl :: proc(fd: i32) -> bool {
	acl := get_acl(fd, 0x100)
	if acl == nil {return errno()^ == ENOENT}
	_ = free_acl(acl)
	return false
}

@(private)
regular :: proc(s: ^posix.stat_t, device: u64) -> bool {
	return s.st_size >= 0 && s.st_size <= MAX_IMAGE && s.st_nlink == 1 &&
	       s.st_uid == posix.geteuid() && transmute(posix._mode_t)s.st_mode == 0o100600 &&
	       identity(s).device == device
}

@(private)
open_file :: proc(dir: i32, name: cstring, device: u64, info: ^posix.stat_t, create: bool) -> (i32, jobs.Failure) {
	flags: posix.O_Flags = {.NOFOLLOW, .NONBLOCK, .CLOEXEC}
	if create {
		flags += {.CREAT, .EXCL, .RDWR}
	} else {
		if posix.fstatat(posix.FD(dir), name, info, {.SYMLINK_NOFOLLOW}) != .OK {
			return -1, .Missing if errno()^ == ENOENT else .IO
		}
		if !regular(info, device) {return -1, .Unsafe}
	}
	fd := i32(posix.openat(posix.FD(dir), name, flags, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return -1, .Unsafe}
	held: posix.stat_t
	if posix.fstat(posix.FD(fd), &held) != .OK || !regular(&held, device) ||
	   (!create && !same(info, &held)) || !no_acl(fd) {
		_ = close_fd(fd)
		return -1, .Unsafe
	}
	info^ = held
	return fd, .None
}

@(private)
transfer :: proc(fd: i32, bytes: []u8, write: bool) -> bool {
	at, interrupted := 0, 0
	for at < len(bytes) {
		remaining := len(bytes) - at
		n := posix.write(posix.FD(fd), &bytes[at], uint(remaining)) if write else
		     posix.read(posix.FD(fd), &bytes[at], uint(remaining))
		if n < 0 && errno()^ == EINTR && interrupted < 64 {
			interrupted += 1
			continue
		}
		if n <= 0 || n > len(bytes) - at {return false}
		at += int(n)
	}
	return true
}

@(private)
sync :: proc(fd: i32) -> bool {
	for _ in 0..<64 {
		if posix.fsync(posix.FD(fd)) == .OK {return true}
		if errno()^ != EINTR {return false}
	}
	return false
}

@(private)
named :: proc(dir: i32, name: cstring, want: Identity) -> bool {
	info: posix.stat_t
	return posix.fstatat(posix.FD(dir), name, &info, {.SYMLINK_NOFOLLOW}) == .OK &&
	       identity(&info) == want
}

@(private)
stable_lock :: proc(dir, fd: i32, name: cstring, id: Identity) -> bool {
	info, held: posix.stat_t
	return posix.fstatat(posix.FD(dir), name, &info, {.SYMLINK_NOFOLLOW}) == .OK &&
	       posix.fstat(posix.FD(fd), &held) == .OK && identity(&info) == id &&
	       regular(&held, id.device) && same(&info, &held) && no_acl(fd)
}

@(private)
current :: proc(t: ^Transaction) -> bool {
	if !ts.private_directory(t.directory) || !named(t.owner, t.child, t.header.directory) ||
	   !stable_lock(t.directory, t.lock, LOCK, t.header.lock) {return false}
	info: posix.stat_t
	if posix.fstatat(posix.FD(t.directory), IMAGE, &info, {.SYMLINK_NOFOLLOW}) != .OK {
		return t.fresh && errno()^ == ENOENT
	}
	return !t.fresh && same(&info, &t.original)
}

@(private)
load :: proc(t: ^Transaction, image: ^jobs.Image, allocator: mem.Allocator) -> jobs.Failure {
	fd, fault := open_file(t.directory, IMAGE, t.header.directory.device, &t.original, false)
	if fault == .Missing {return .Corrupt}
	if fault != .None {return fault}
	buf, err := make([]u8, int(t.original.st_size), allocator)
	if err != nil {
		_ = close_fd(fd)
		return .IO
	}
	read := transfer(fd, buf, false)
	info: posix.stat_t
	stable := posix.fstat(posix.FD(fd), &info) == .OK && same(&info, &t.original)
	closed := close_fd(fd)
	if !read || !closed {return .IO}
	if !stable || !current(t) {return .Unsafe}
	return decode(buf, image, t.header, allocator)
}

Recheck :: #type proc(data: rawptr) -> bool
Apply :: #type proc(image: ^jobs.Image, allocator: mem.Allocator, data: rawptr) -> jobs.Result

@(private)
temp_name :: proc(out: ^[37]u8) -> cstring {
	copy(out[:], "tmp-")
	random: [16]u8
	crypto.rand_bytes(random[:])
	digits := "0123456789abcdef"
	for b, i in random {
		out[4 + 2*i], out[5 + 2*i] = digits[b >> 4], digits[b & 15]
	}
	return cstring(&out[0])
}

@(private)
publish :: proc(t: ^Transaction, buf: []u8, data: rawptr, recheck: Recheck) -> jobs.Failure {
	name: [37]u8
	temp := temp_name(&name)
	info: posix.stat_t
	fd, fault := open_file(t.directory, temp, t.header.directory.device, &info, true)
	if fault != .None {return fault}
	wrote := transfer(fd, buf, true) && sync(fd) &&
	         posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0
	closed := close_fd(fd)
	if !wrote || !closed || !named(t.directory, temp, identity(&info)) ||
	   !current(t) || recheck == nil || !recheck(data) {
		_ = posix.unlinkat(posix.FD(t.directory), temp, {})
		return .IO
	}
	if posix.renameat(posix.FD(t.directory), temp, posix.FD(t.directory), IMAGE) != .OK {
		_ = posix.unlinkat(posix.FD(t.directory), temp, {})
		return .IO
	}
	if !sync(t.directory) || (t.fresh && !sync(t.owner)) {return .Unknown}
	return .None
}

@(private)
locked :: proc(t: ^Transaction, write: bool, data: rawptr, recheck: Recheck, apply: Apply) -> jobs.Result {
	flags := i32(2 if write else 1)
	if flock(t.lock, flags | 4) != 0 {
		return {.Busy if errno()^ == EWOULDBLOCK else .IO, 0, false}
	}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {return {.IO, 0, false}}
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	image, err := new(jobs.Image, allocator)
	if err != nil {return {.IO, 0, false}}
	before_pending := 0
	if !t.fresh {
		if failure := load(t, image, allocator); failure != .None {return {failure, 0, false}}
		before_pending = protected_pending(image)
	} else if !sync(t.lock) || !current(t) {
		return {.IO, 0, false}
	}
	if recheck == nil || !recheck(data) {return {.Unsafe, 0, false}}
	result := apply(image, allocator, data)
	if result.failure != .None {return result}
	if !result.changed {
		if !current(t) || !recheck(data) {return {.Unsafe, 0, false}}
		// An exact write retry may be observing a renamed image whose
		// original caller could not confirm the directory sync.
		if write && result.id != 0 && (!sync(t.directory) || !sync(t.owner)) {return {.Unknown, 0, false}}
		return result
	}
	if !write {return {.Denied, 0, false}}
	bytes, failure := encode(image, t.header, allocator)
	if failure != .None {return {failure, 0, false}}
	if failure = image_budget_ok(len(bytes), image, before_pending, allocator); failure != .None {
		return {failure, 0, false}
	}
	failure = publish(t, bytes[:], data, recheck)
	if failure != .None {return {failure, 0, false}}
	return result
}

// The caller owns the policy directory and supplies a synchronous named-path
// recheck. No reference into the transaction arena may escape the callback.
with_image :: proc(owner: i32, write, provision: bool, data: rawptr, recheck: Recheck, apply: Apply) -> jobs.Result {
	if apply == nil || !ts.private_directory(owner) {return {.Unsafe, 0, false}}
	owner_id, known := fd_identity(owner)
	if !known {return {.IO, 0, false}}
	dir := i32(posix.openat(posix.FD(owner), CHILD, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if dir < 0 {
		if errno()^ != ENOENT {return {.Unsafe, 0, false}}
		if !provision || !write {return {.Missing, 0, false}}
		return provision_directory(owner, owner_id, data, recheck, apply)
	}
	result := with_directory(owner, dir, owner_id, CHILD, write, false, data, recheck, apply)
	if !close_fd(dir) && result.failure == .None {
		return {.Unknown if result.changed else .IO, 0, false}
	}
	return result
}

// Initial publication uses a private staging directory so an invalid bind
// cannot leave a publicly named but uninitialized store behind.
@(private)
provision_directory :: proc(owner: i32, owner_id: Identity, data: rawptr, recheck: Recheck, apply: Apply) -> jobs.Result {
	name: [37]u8
	temp := temp_name(&name)
	parent := posix.FD(owner)
	if posix.mkdirat(parent, temp, transmute(posix.mode_t)u16(0o700)) != .OK {return {.IO, 0, false}}
	fd := posix.openat(parent, temp, {.DIRECTORY, .NOFOLLOW, .CLOEXEC})
	if fd < 0 {
		_ = posix.unlinkat(parent, temp, {.REMOVEDIR})
		return {.IO, 0, false}
	}
	initial := with_directory(owner, i32(fd), owner_id, temp, true, true, data, recheck, apply)
	result := initial
	installed := false
	if result.failure == .None && result.changed && recheck(data) {
		installed = rx.rename(parent, temp, parent, CHILD)
		if !installed {result = {.Busy if errno()^ == EEXIST else .IO, 0, false}}
	} else if result.failure == .None {
		result = {.IO, 0, false}
	}
	if !installed {
		_ = posix.unlinkat(fd, IMAGE, {})
		_ = posix.unlinkat(fd, LOCK, {})
		_ = posix.unlinkat(parent, temp, {.REMOVEDIR})
	}
	closed := close_fd(i32(fd))
	if installed && (!sync(owner) || !closed) {return {.Unknown, 0, false}}
	return result
}

@(private)
with_directory :: proc(owner, dir: i32, owner_id: Identity, child: cstring, write, fresh: bool,
                       data: rawptr, recheck: Recheck, apply: Apply) -> jobs.Result {
	if !ts.private_directory(dir) {return {.Unsafe, 0, false}}
	dir_id, known := fd_identity(dir)
	if !known {return {.IO, 0, false}}
	info: posix.stat_t
	lock, failure := open_file(dir, LOCK, dir_id.device, &info, fresh)
	if failure != .None {return {.Corrupt if failure == .Missing else failure, 0, false}}
	t := Transaction{
		owner = owner, directory = dir, lock = lock, fresh = fresh, child = child,
		header = {version = VERSION, owner = owner_id, directory = dir_id, lock = identity(&info)},
	}
	result := locked(&t, write, data, recheck, apply)
	if !close_fd(lock) && result.failure == .None {
		return {.Unknown if result.changed else .IO, 0, false}
	}
	return result
}

// A lifetime owner is distinct from the short image transaction lock.
// Its inode must be recorded in the binding before the caller may fire.
Fire_Lock :: struct {
	fd: i32,
	id, directory: Identity,
	held: bool,
}

@(private)
fire_name :: proc(job: string, out: ^[38]u8) -> cstring {
	copy(out[:], "fire-")
	copy(out[5:], job)
	return cstring(&out[0])
}

fire_open :: proc(owner: i32, job: string, expect: Identity) -> (Fire_Lock, jobs.Failure) {
	if len(job) != 32 {return {}, .Unsafe}
	dir := i32(posix.openat(posix.FD(owner), CHILD, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if dir < 0 {return {}, .Unsafe}
	lock, failure := fire_open_at(dir, job, expect)
	if !close_fd(dir) && failure == .None {
		_ = fire_close(&lock)
		return {}, .IO
	}
	return lock, failure
}

@(private)
fire_open_at :: proc(dir: i32, job: string, expect: Identity) -> (Fire_Lock, jobs.Failure) {
	id, ok := fd_identity(dir)
	if !ok || !ts.private_directory(dir) {return {}, .Unsafe}
	buf: [38]u8
	name := fire_name(job, &buf)
	info: posix.stat_t
	fd, failure := open_file(dir, name, id.device, &info, false)
	if failure == .Missing && expect == {} {
		fd, failure = open_file(dir, name, id.device, &info, true)
	}
	if failure != .None {return {}, failure}
	file := identity(&info)
	if expect != {} && file != expect {
		_ = close_fd(fd)
		return {}, .Unsafe
	}
	if flock(fd, 2 | 4) != 0 {
		why := jobs.Failure.Busy if errno()^ == EWOULDBLOCK else jobs.Failure.IO
		_ = close_fd(fd)
		return {}, why
	}
	if !named(dir, name, file) || (expect == {} && (!sync(fd) || !sync(dir))) {
		_ = close_fd(fd)
		return {}, .IO
	}
	return {fd, file, id, true}, .None
}

fire_current :: proc(owner: i32, job: string, lock: ^Fire_Lock) -> bool {
	if !lock.held || len(job) != 32 {return false}
	dir := i32(posix.openat(posix.FD(owner), CHILD, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if dir < 0 {return false}
	buf: [38]u8
	id, ok := fd_identity(dir)
	same := ok && id == lock.directory && ts.private_directory(dir) &&
	        stable_lock(dir, lock.fd, fire_name(job, &buf), lock.id)
	closed := close_fd(dir)
	return same && closed
}

fire_close :: proc(lock: ^Fire_Lock) -> bool {
	if !lock.held {return true}
	closed := close_fd(lock.fd)
	lock^ = {}
	return closed
}
