#+build darwin
package eventhistory

// Descriptor helpers. Every directory below "/" is opened without following
// links. The base, its data directory and the data file must be effectively
// owned with no group or other access. Nothing is created or modified.

import libc "core:c"
import "core:sys/posix"
import "core:unicode/utf8"

foreign import lc_libc "system:c"

@(default_calling_convention = "c")
foreign lc_libc {
	@(private, link_name = "__error")
	lc_errno :: proc() -> ^i32 ---
	@(private, link_name = "flock")
	lc_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "usleep")
	lc_usleep :: proc(us: libc.uint) -> libc.int ---
}

// Test builds only: a callback run between the scan and the final checks.
FAULTS :: #config(EVENTHISTORY_FAULTS, false)

when FAULTS {
	@(private)
	publish_hook: proc(data: rawptr)
	@(private)
	publish_hook_data: rawptr

	set_publish_hook :: proc(hook: proc(data: rawptr), data: rawptr) {
		publish_hook, publish_hook_data = hook, data
	}
}

@(private)
before_publish :: proc() {
	when FAULTS {
		if publish_hook != nil {
			publish_hook(publish_hook_data)
		}
	}
}

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
EWOULDBLOCK :: 35

@(private)
MAX_PATH_BYTES :: 1023

// The same admission as localconfig.valid_root, applied to the public entry
// points so that a library caller gets the same refusal as the host.
@(private)
canonical_root :: proc(root: string) -> bool {
	if len(root) < 2 || len(root) > MAX_PATH_BYTES || root[0] != '/' || !utf8.valid_string(root) {
		return false
	}
	start := 1
	for i in 1 ..= len(root) {
		if i < len(root) && root[i] != '/' {
			if root[i] < 0x20 || root[i] == 0x7f {
				return false
			}
			continue
		}
		component := root[start:i]
		if len(component) == 0 || len(component) > 255 || component == "." || component == ".." {
			return false
		}
		start = i + 1
	}
	return true
}

// A NUL-terminated copy of at most 255 bytes.
@(private)
Name :: struct {
	buf: [256]u8,
}

@(private)
name_of :: proc(text: string) -> Name {
	n: Name
	copy(n.buf[:255], text)
	return n
}

@(private)
cstr :: proc(n: ^Name) -> cstring {
	return cstring(&n.buf[0])
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {
		posix.close(posix.FD(fd))
	}
}

@(private)
Identity :: struct {
	device, inode, size, links: u64,
	mode, uid:                  u32,
	modified, changed:          posix.timespec,
}

@(private)
identity_of :: proc(s: posix.stat_t) -> Identity {
	return Identity {
		device = u64(u32(s.st_dev)),
		inode = u64(s.st_ino),
		size = u64(max(s.st_size, 0)),
		links = u64(s.st_nlink),
		mode = u32(transmute(posix._mode_t)s.st_mode),
		uid = u32(s.st_uid),
		modified = s.st_mtim,
		changed = s.st_ctim,
	}
}

@(private)
same_identity :: proc(a, b: Identity) -> bool {
	return a.device == b.device && a.inode == b.inode && a.size == b.size && a.links == b.links &&
		a.mode == b.mode && a.uid == b.uid && a.modified == b.modified && a.changed == b.changed
}

@(private)
stat_fd :: proc(fd: i32) -> (Identity, bool) {
	s: posix.stat_t
	if posix.fstat(posix.FD(fd), &s) != .OK {
		return {}, false
	}
	return identity_of(s), true
}

// found=false with ok=true means the name does not exist.
@(private)
stat_at :: proc(dir: i32, leaf: string) -> (id: Identity, found, ok: bool) {
	n := name_of(leaf)
	s: posix.stat_t
	if posix.fstatat(posix.FD(dir), cstr(&n), &s, {.SYMLINK_NOFOLLOW}) == .OK {
		return identity_of(s), true, true
	}
	return {}, false, lc_errno()^ == ENOENT
}

@(private)
private_owner :: proc(id: Identity) -> bool {
	return id.uid == u32(posix.geteuid()) && id.mode & 0o077 == 0
}

@(private)
regular_private :: proc(id: Identity) -> bool {
	return id.mode & 0o170000 == 0o100000 && id.mode & 0o7000 == 0 && id.links == 1 && private_owner(id)
}

@(private)
open_directory :: proc(parent: i32, component: string) -> (fd: i32, err: Error) {
	n := name_of(component)
	fd = i32(posix.openat(posix.FD(parent), cstr(&n), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		return -1, lc_errno()^ == ENOENT ? .Missing : .Unsafe
	}
	return fd, .None
}

// The pinned base and data directory of one read.
@(private)
Dirs :: struct {
	base, data:       i32,
	base_id, data_id: Identity,
}

@(private)
dirs_close :: proc(d: ^Dirs) {
	close_fd(d.data)
	close_fd(d.base)
	d.base, d.data = -1, -1
}

// A missing base is an error. A missing data directory is reported through
// `absent` with the base still admitted.
@(private)
dirs_open :: proc(root, data: string) -> (d: Dirs, absent: bool, err: Error) {
	d.base, d.data = -1, -1
	if !canonical_root(root) {
		return d, false, .Bad_Root
	}
	current := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if current < 0 {
		return d, false, .Io
	}
	start := 1
	for start < len(root) {
		end := start
		for end < len(root) && root[end] != '/' {
			end += 1
		}
		child, child_err := open_directory(current, root[start:end])
		close_fd(current)
		if child_err != .None {
			return d, false, child_err
		}
		current = child
		start = end + 1
	}
	d.base = current
	ok: bool
	d.base_id, ok = stat_fd(d.base)
	if !ok || !private_owner(d.base_id) {
		dirs_close(&d)
		return d, false, .Unsafe
	}
	child, child_err := open_directory(d.base, data)
	if child_err == .Missing {
		return d, true, .None
	}
	if child_err != .None {
		dirs_close(&d)
		return d, false, child_err
	}
	d.data = child
	d.data_id, ok = stat_fd(d.data)
	if !ok || !private_owner(d.data_id) {
		dirs_close(&d)
		return d, false, .Unsafe
	}
	return d, false, .None
}

// The path still names the same private directories.
@(private)
dirs_unchanged :: proc(d: ^Dirs, root, data: string) -> bool {
	again, absent, err := dirs_open(root, data)
	defer dirs_close(&again)
	return err == .None && !absent &&
		again.base_id.device == d.base_id.device && again.base_id.inode == d.base_id.inode &&
		again.data_id.device == d.data_id.device && again.data_id.inode == d.data_id.inode
}

// Inspect, open without blocking or following, and compare identities.
@(private)
open_leaf :: proc(dir: i32, leaf: string) -> (fd: i32, id: Identity, err: Error) {
	named, found, ok := stat_at(dir, leaf)
	if !ok {
		return -1, {}, .Io
	}
	if !found {
		return -1, {}, .Missing
	}
	if !regular_private(named) {
		return -1, {}, .Unsafe
	}
	n := name_of(leaf)
	fd = i32(posix.openat(posix.FD(dir), cstr(&n), {.NOFOLLOW, .CLOEXEC, .NONBLOCK, .NOCTTY}))
	if fd < 0 {
		return -1, {}, .Unsafe
	}
	id, ok = stat_fd(fd)
	if !ok || !same_identity(id, named) {
		close_fd(fd)
		return -1, {}, .Changed
	}
	return fd, id, .None
}

// Shared advisory lock with a bounded wait of about one second.
@(private)
lock_shared :: proc(fd: i32) -> Error {
	for _ in 0 ..< 200 {
		if lc_flock(fd, 1 | 4) == 0 {
			return .None // LOCK_SH | LOCK_NB
		}
		code := lc_errno()^
		if code == EINTR {
			continue
		}
		if code != EWOULDBLOCK {
			return .Io
		}
		lc_usleep(5000)
	}
	return .Busy
}

// Read up to len(dst) bytes. n == 0 with ok means end of file.
@(private)
read_some :: proc(fd: i32, dst: []u8) -> (n: int, ok: bool) {
	for _ in 0 ..< 16 {
		got := posix.read(posix.FD(fd), raw_data(dst), uint(len(dst)))
		if got >= 0 {
			return int(got), true
		}
		if lc_errno()^ != EINTR {
			break
		}
	}
	return 0, false
}
