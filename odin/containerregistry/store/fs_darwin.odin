#+build darwin
package containerregistry_store

// Private descriptor IO. Directories are walked from "/" without following
// links. The application directory is 0700 and effectively owned. Registry and
// lock files are single link 0600 regular files. Reads create nothing. Writers
// lock, reload, decide, publish a synced private sibling by rename and sync the
// directory before acknowledging.

import libc "core:c"
import "core:sys/posix"
import "core:time"
import reg ".."

foreign import cr_libc "system:c"

@(default_calling_convention = "c")
foreign cr_libc {
	@(private, link_name = "__error")
	cr_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	cr_flock :: proc(fd: i32, operation: i32) -> i32 ---
}

// Test only fault points. Ordinary builds contain none of them.
FAULTS :: #config(CONTAINERREGISTRY_FAULTS, false)
// Test only process death after the sibling is synced and before the rename.
CRASH_BEFORE_RENAME :: #config(CONTAINERREGISTRY_CRASH_BEFORE_RENAME, false)

Fault :: enum u8 {
	None,
	Write,
	File_Sync,
	Rename,
	Dir_Sync,
}

when FAULTS {
	@(private)
	fault_next: Fault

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

@(private) EINTR :: 4
@(private) ENOENT :: 2
@(private) EEXIST :: 17
@(private) ENOTDIR :: 20
@(private) EWOULDBLOCK :: 35
@(private) ELOOP :: 62

@(private)
Meta :: struct {
	links, size: u64,
	uid, mode:   u32,
}

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK || s.st_size < 0 {return {}, false}
	return Meta{
			links = u64(s.st_nlink),
			size = u64(s.st_size),
			uid = u32(s.st_uid),
			mode = u32(transmute(posix._mode_t)s.st_mode),
		},
		true
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
Cname :: struct {
	buf: [256]u8,
}

@(private)
cname :: proc(name: string, c: ^Cname) -> (cstring, bool) {
	if len(name) == 0 || len(name) >= len(c.buf) {return nil, false}
	copy(c.buf[:], name)
	c.buf[len(name)] = 0
	return cstring(&c.buf[0]), true
}

@(private)
open_error :: proc() -> Error {
	switch cr_errno()^ {
	case ELOOP, ENOTDIR: return .Unsafe
	}
	return .IO
}

@(private)
DIR_FLAGS :: posix.O_Flags{.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}

// Open the application directory. missing reports an absent component on a
// read. With create the last component alone may be made.
@(private)
open_root :: proc(root: string, create: bool) -> (fd: i32, missing: bool, err: Error) {
	if !reg.valid_path(root) {return -1, false, .Bad_Root}
	cur := i32(posix.open("/", DIR_FLAGS))
	if cur < 0 {return -1, false, .IO}
	keep := false
	defer if !keep {close_fd(cur)}
	start := 1
	for start < len(root) {
		end := start
		for end < len(root) && root[end] != '/' {end += 1}
		c: Cname
		name, ok := cname(root[start:end], &c)
		if !ok {return -1, false, .Bad_Root}
		made := false
		next := i32(posix.openat(posix.FD(cur), name, DIR_FLAGS))
		if next < 0 && cr_errno()^ == ENOENT {
			if !create {return -1, true, .None}
			if end != len(root) {return -1, false, .Bad_Root}
			if posix.mkdirat(posix.FD(cur), name, transmute(posix.mode_t)u16(0o700)) == .OK {
				made = true
			} else if cr_errno()^ != EEXIST {
				return -1, false, .IO
			}
			next = i32(posix.openat(posix.FD(cur), name, DIR_FLAGS))
		}
		if next < 0 {return -1, false, open_error()}
		close_fd(cur)
		cur = next
		if made {
			if posix.fchmod(posix.FD(cur), transmute(posix.mode_t)u16(0o700)) != .OK {return -1, false, .IO}
		}
		start = end + 1
	}
	m, ok := fd_meta(cur)
	// 0o040700 is a directory with owner access only.
	if !ok || m.mode != 0o040700 || m.uid != u32(posix.geteuid()) {return -1, false, .Unsafe}
	keep = true
	return cur, false, .None
}

@(private)
file_private :: proc(m: Meta) -> bool {
	return m.mode == 0o100600 && m.links == 1 && m.uid == u32(posix.geteuid())
}

// Read one private document of at most limit bytes. A file replaced between
// open and check shows no link and is opened again. The caller deletes data.
@(private)
read_private :: proc(dir: i32, file: string, limit: int, allocator := context.allocator) -> (data: []u8, missing: bool, err: Error) {
	c: Cname
	name, named := cname(file, &c)
	if !named {return nil, false, .IO}
	for _ in 0 ..< 64 {
		fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if fd < 0 {
			if cr_errno()^ == ENOENT {return nil, true, .None}
			return nil, false, open_error()
		}
		defer close_fd(fd)
		m, ok := fd_meta(fd)
		if !ok {return nil, false, .IO}
		if m.links == 0 {continue}
		if !file_private(m) {return nil, false, .Unsafe}
		if m.size > u64(limit) {return nil, false, .Invalid}
		want := int(m.size) + 1
		buf, alloc_err := make([]u8, want, allocator)
		if alloc_err != nil {return nil, false, .Out_Of_Memory}
		done := 0
		for done < want {
			left := want - done
			n := posix.read(posix.FD(fd), raw_data(buf[done:]), libc.size_t(left))
			if n < 0 {
				if cr_errno()^ == EINTR {continue}
				delete(buf, allocator)
				return nil, false, .IO
			}
			if n == 0 {break}
			done += int(n)
		}
		if done != int(m.size) {
			delete(buf, allocator)
			return nil, false, .Unsafe
		}
		return buf[:done], false, .None
	}
	return nil, false, .Busy
}

// Read one other private file of the application root, such as config.toml,
// under the same ownership, mode and link rules. It creates nothing. The caller
// deletes data.
read_root_file :: proc(root, file: string, limit: int, allocator := context.allocator) -> (data: []u8, missing: bool, err: Error) {
	dir, absent, root_err := open_root(root, false)
	if root_err != .None || absent {return nil, absent, root_err}
	defer close_fd(dir)
	return read_private(dir, file, limit, allocator)
}

@(private)
load_at :: proc(dir: i32, snapshot: ^reg.Snapshot) -> Error {
	data, missing, err := read_private(dir, FILE_NAME, reg.MAX_DOCUMENT_BYTES, snapshot.allocator)
	if err != .None || missing {return err}
	defer delete(data, snapshot.allocator)
	return parse_document(data, snapshot)
}

// Read a whole snapshot into an initialized empty one. A missing directory or
// file is an empty registry. On error the snapshot is left empty.
load :: proc(root: string, snapshot: ^reg.Snapshot) -> Error {
	dir, missing, err := open_root(root, false)
	if err != .None || missing {return err}
	defer close_fd(dir)
	err = load_at(dir, snapshot)
	if err != .None {
		allocator := snapshot.allocator
		reg.snapshot_destroy(snapshot)
		reg.snapshot_init(snapshot, allocator)
	}
	return err
}

@(private)
lock_registry :: proc(dir: i32) -> (fd: i32, err: Error) {
	c: Cname
	name, named := cname(LOCK_NAME, &c)
	if !named {return -1, .IO}
	mode := transmute(posix.mode_t)u16(0o600)
	fd = i32(posix.openat(posix.FD(dir), name, {.CREAT, .EXCL, .RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, mode))
	if fd >= 0 {
		if posix.fchmod(posix.FD(fd), mode) != .OK {
			close_fd(fd)
			return -1, .IO
		}
	} else {
		if cr_errno()^ != EEXIST {return -1, open_error()}
		fd = i32(posix.openat(posix.FD(dir), name, {.RDWR, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if fd < 0 {return -1, open_error()}
	}
	m, ok := fd_meta(fd)
	if !ok || !file_private(m) {
		close_fd(fd)
		return -1, .Unsafe
	}
	// LOCK_EX | LOCK_NB, bounded to about twenty seconds.
	for _ in 0 ..< 4000 {
		if cr_flock(fd, 2 | 4) == 0 {return fd, .None}
		code := cr_errno()^
		if code == EINTR {continue}
		if code != EWOULDBLOCK {
			close_fd(fd)
			return -1, .IO
		}
		time.sleep(5 * time.Millisecond)
	}
	close_fd(fd)
	return -1, .Busy
}

@(private)
write_all :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		left := len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), libc.size_t(left))
		if n < 0 {
			if cr_errno()^ == EINTR {continue}
			return false
		}
		if n == 0 {return false}
		done += int(n)
	}
	return true
}

@(private)
scratch_name :: proc(buf: []u8, pid, attempt: int) -> string {
	n := copy(buf, ".containers.")
	for value, part in ([2]int{pid, attempt}) {
		digits: [20]u8
		i := len(digits)
		v := value
		for {
			i -= 1
			digits[i] = u8('0' + v % 10)
			v /= 10
			if v == 0 {break}
		}
		n += copy(buf[n:], digits[i:])
		if part == 0 {n += copy(buf[n:], ".")}
	}
	n += copy(buf[n:], ".tmp")
	return string(buf[:n])
}

// Replace the document. Every failure before the rename leaves it unchanged and
// removes only the sibling this call created.
@(private)
publish :: proc(dir: i32, data: []u8) -> Error {
	scratch: Cname
	target_buf: Cname
	stage: cstring
	fd: i32 = -1
	name_buf: [64]u8
	for attempt in 0 ..< 64 {
		text := scratch_name(name_buf[:], int(posix.getpid()), attempt)
		ok: bool
		stage, ok = cname(text, &scratch)
		if !ok {return .IO}
		fd = i32(posix.openat(posix.FD(dir), stage, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {break}
		if cr_errno()^ != EEXIST {return .IO}
	}
	if fd < 0 {return .IO}
	defer close_fd(fd)
	renamed := false
	defer if !renamed {_ = posix.unlinkat(posix.FD(dir), stage, {})}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return .IO}
	if fault_hit(.Write) {
		_ = write_all(fd, data[:len(data) / 2])
		return .IO
	}
	if !write_all(fd, data) {return .IO}
	// 51 is F_FULLFSYNC.
	if fault_hit(.File_Sync) || posix.fsync(posix.FD(fd)) != .OK || posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) != 0 {
		return .IO
	}
	if CRASH_BEFORE_RENAME {posix._exit(70)}
	target, ok := cname(FILE_NAME, &target_buf)
	if !ok || fault_hit(.Rename) {return .IO}
	if posix.renameat(posix.FD(dir), stage, posix.FD(dir), target) != .OK {return .IO}
	renamed = true
	if fault_hit(.Dir_Sync) || posix.fsync(posix.FD(dir)) != .OK {return .Uncertain}
	return .None
}

// Apply one typed change under the exclusive lock. status reports a refusal by
// the pure decision. err reports storage. The registry bytes change only when
// both are clean, or when err is Uncertain.
commit :: proc(root: string, change: reg.Change, allocator := context.allocator) -> (status: reg.Status, err: Error) {
	dir, _, root_err := open_root(root, true)
	if root_err != .None {return .Ok, root_err}
	defer close_fd(dir)
	lock, lock_err := lock_registry(dir)
	if lock_err != .None {return .Ok, lock_err}
	// Closing the descriptor releases the lock.
	defer close_fd(lock)

	snapshot: reg.Snapshot
	reg.snapshot_init(&snapshot, allocator)
	defer reg.snapshot_destroy(&snapshot)
	if load_err := load_at(dir, &snapshot); load_err != .None {return .Ok, load_err}
	if status = reg.apply(&snapshot, change); status != .Ok {return status, .None}

	buf, alloc_err := make([]u8, reg.MAX_DOCUMENT_BYTES, allocator)
	if alloc_err != nil {return .Ok, .Out_Of_Memory}
	defer delete(buf, allocator)
	n, fits := render_document(&snapshot, buf)
	if !fits {return .Ok, .Too_Large}
	check: reg.Snapshot
	reg.snapshot_init(&check, allocator)
	defer reg.snapshot_destroy(&check)
	if parse_err := parse_document(buf[:n], &check); parse_err != .None {return .Ok, parse_err}
	return .Ok, publish(dir, buf[:n])
}
