#+build darwin
// Darwin host of `noko document`. The only code that touches paths, signals or stdio.
//
// Authority walk: screen cached mountpoints before opening any descriptor. Walk
// from "/" by read-only directory descriptors, each opened without
// following links and close-on-exec. The final descriptor must spell exactly as the
// kernel spells it (F_GETPATH), sit on a local volume (MNT_LOCAL) and carry no extended
// ACL; any failed or indeterminate check refuses. Existing children are checked by their
// stored leaf spelling and ACL through descriptor-relative no-follow calls, never read.
// The same pinned descriptor is lent to anydoc/local, which repeats admission.
package documentcli

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:sys/posix"
import anydoc "../anydoc"
import local "../anydoc/local"

foreign import libc "system:c"

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno_loc :: proc() -> ^c.int ---
	@(private, link_name = "acl_get_fd_np")
	c_acl_get_fd :: proc(fd: c.int, kind: c.int) -> rawptr ---
	@(private, link_name = "acl_free")
	c_acl_free :: proc(acl: rawptr) -> c.int ---
	@(private, link_name = "getattrlistat")
	c_getattrlistat :: proc(fd: c.int, path: cstring, attrs: rawptr, buf: rawptr, size: c.size_t, options: c.ulong) -> c.int ---
	@(private, link_name = "sigaction")
	c_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
	@(private, link_name = "dup2")
	c_dup2 :: proc(from: c.int, to: c.int) -> c.int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: c.size_t) -> c.ssize_t ---
}

when ODIN_ARCH == .arm64 {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstatfs")
		c_fstatfs :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
} else {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstatfs$INODE64")
		c_fstatfs :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
}

@(private) EINTR :: 4
@(private) EINTR_RETRIES :: 16
@(private) STDOUT_FD :: c.int(1)
@(private) STDERR_FD :: c.int(2)
@(private) ENOENT :: 2
@(private) EAGAIN :: 35
@(private) ELOOP :: 62
@(private) SIGINT :: 2
@(private) SIGPIPE :: 13
@(private) SIG_IGN :: uintptr(1)
@(private) F_GETPATH :: 50
@(private) MNT_LOCAL :: 0x1000
@(private) ACL_TYPE_EXTENDED :: 0x100
@(private) FSOPT_NOFOLLOW :: 0x1
@(private) ATTR_BIT_MAP_COUNT :: 5
@(private) ATTR_CMN_NAME :: 0x1
// struct statfs: f_flags is a u32 at byte 64.
@(private) STATFS_FLAGS_OFFSET :: 64
// getattrlist reply: u32 total length, then attrreference_t { i32 offset from itself, u32 length with NUL }.
@(private) ATTR_LENGTH_OFFSET :: 0
@(private) ATTR_REF_OFFSET :: 4
@(private) ATTR_REF_LENGTH_OFFSET :: 8
@(private) ATTR_HEADER_BYTES :: 12

@(private)
read_u32_le :: proc(b: []u8) -> u32 {
	return u32(b[0]) | u32(b[1]) << 8 | u32(b[2]) << 16 | u32(b[3]) << 24
}

@(private)
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

@(private)
Attrlist :: struct {
	bitmapcount: u16,
	reserved:    u16,
	commonattr:  u32,
	volattr:     u32,
	dirattr:     u32,
	fileattr:    u32,
	forkattr:    u32,
}

// Latched by SIGINT, sampled by the probe before each item start.
@(private)
sigint_seen: u32

@(private)
on_sigint :: proc "c" (sig: c.int) {
	intrinsics.atomic_store(&sigint_seen, 1)
}

@(private)
probe_cancelled :: proc(ctx: rawptr) -> bool {
	return intrinsics.atomic_load(&sigint_seen) != 0
}

@(private)
errno :: proc() -> c.int {
	return c_errno_loc()^
}

@(private)
open_dir_at :: proc(parent: i32, name: string) -> (fd: i32, f: Root_Failure) {
	buf: [anydoc.MAX_NAME_BYTES + 1]u8
	if len(name) > anydoc.MAX_NAME_BYTES {return -1, .Open}
	copy(buf[:], name)
	for _ in 0 ..= EINTR_RETRIES {
		r := i32(posix.openat(posix.FD(parent), cstring(&buf[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		if r >= 0 {return r, .None}
		e := errno()
		if e == EINTR {continue}
		if e == ELOOP {return -1, .Alias}
		return -1, .Open
	}
	return -1, .Open
}

// The calls of the authority walk, so that a test can follow each descriptor it
// owns. `fds` supplies `dup_above` and `close`. `user` is borrowed for the walk.
@(private)
Walk_Calls :: struct {
	fds:       Guard_Calls,
	preflight: proc(user: rawptr, root: string) -> Root_Failure,
	open_top:  proc(user: rawptr) -> (c.int, Root_Failure),
	open_at:   proc(user: rawptr, parent: c.int, name: string) -> (c.int, Root_Failure),
	verify:    proc(user: rawptr, fd: c.int, root: string) -> Root_Failure,
}

// Opens `root` component by component. The result is one owned descriptor above the
// standard slots, or -1 with nothing left open. A directory in a standard slot would be
// taken for stderr and redirected by the guard of the converter run.
@(private)
walk_root :: proc(calls: Walk_Calls, root: string) -> (c.int, Root_Failure) {
	// The caller validated the spelling (root_ok); this walk never expands or normalizes.
	user := calls.fds.user
	screen := calls.preflight(user, root)
	when MUTANT == "bypass_mount" {
		if screen == .Not_Local {screen = .None}
	}
	if screen != .None {return -1, screen}
	cur, tf := calls.open_top(user)
	if tf != .None {return -1, tf}
	start := 1
	for i in 1 ..= len(root) {
		if i == len(root) || root[i] == '/' {
			next, nf := calls.open_at(user, cur, root[start:i])
			// A parent that did not close may still hold a standard slot: refuse.
			released := calls.fds.close(user, cur) == 0
			if nf != .None {return -1, nf}
			if !released {
				_ = calls.fds.close(user, next)
				return -1, .Open
			}
			cur = next
			start = i + 1
		}
	}
	if vf := calls.verify(user, cur, root); vf != .None {
		_ = calls.fds.close(user, cur)
		return -1, vf
	}
	safe, ok := lift_fd(calls.fds, cur)
	if !ok {return -1, .Open}
	return safe, .None
}

@(private)
real_walk_calls :: proc() -> Walk_Calls {
	open_top :: proc(user: rawptr) -> (c.int, Root_Failure) {
		fd := c.int(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
		return fd, .None if fd >= 0 else .Open
	}
	open_at :: proc(user: rawptr, parent: c.int, name: string) -> (c.int, Root_Failure) {
		fd, f := open_dir_at(i32(parent), name)
		return c.int(fd), f
	}
	verify :: proc(user: rawptr, fd: c.int, root: string) -> Root_Failure {
		return verify_root(i32(fd), root)
	}
	return Walk_Calls{fds = real_guard_calls(), preflight = mount_preflight, open_top = open_top, open_at = open_at, verify = verify}
}

@(private)
host_open_root :: proc(ctx: rawptr, root: string) -> (i32, Root_Failure) {
	fd, f := walk_root(real_walk_calls(), root)
	return i32(fd), f
}

@(private)
verify_root :: proc(fd: i32, root: string) -> Root_Failure {
	// The kernel's spelling of the opened directory must equal the request exactly.
	path: [1024]u8
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_GETPATH), &path) != 0 {return .Indeterminate}
	n := 0
	for n < len(path) && path[n] != 0 {n += 1}
	if n == len(path) || string(path[:n]) != root {return .Alias}
	// Local volume only.
	st: [4096]u8
	if c_fstatfs(c.int(fd), &st[0]) != 0 {return .Indeterminate}
	flags := read_u32_le(st[STATFS_FLAGS_OFFSET:])
	if flags & MNT_LOCAL == 0 {return .Not_Local}
	return fd_acl(fd)
}

// No extended ACL, including deny-only ones. Absence is ENOENT; anything else refuses.
@(private)
fd_acl :: proc(fd: i32) -> Root_Failure {
	for _ in 0 ..= EINTR_RETRIES {
		acl := c_acl_get_fd(c.int(fd), ACL_TYPE_EXTENDED)
		if acl != nil {
			_ = c_acl_free(acl)
			return .Acl
		}
		e := errno()
		if e == ENOENT {return .None}
		if e != EINTR {return .Indeterminate}
	}
	return .Indeterminate
}

// The leaf spelling stored in the directory entry, via descriptor-relative no-follow
// attributes. ok is false when the call fails.
@(private)
stored_name :: proc(dir: i32, name: cstring, out: []u8) -> (n: int, ok: bool) {
	attrs := Attrlist {
		bitmapcount = ATTR_BIT_MAP_COUNT,
		commonattr  = ATTR_CMN_NAME,
	}
	buf: [1024]u8
	for _ in 0 ..= EINTR_RETRIES {
		if c_getattrlistat(c.int(dir), name, &attrs, &buf[0], c.size_t(len(buf)), FSOPT_NOFOLLOW) == 0 {
			// u32 length, then attrreference_t { i32 offset from itself, u32 length with NUL }.
			total := int(read_u32_le(buf[ATTR_LENGTH_OFFSET:]))
			off := int(i32(read_u32_le(buf[ATTR_REF_OFFSET:])))
			length := int(read_u32_le(buf[ATTR_REF_LENGTH_OFFSET:]))
			start := ATTR_REF_OFFSET + off
			if total > len(buf) || length < 1 || off < 0 || start < ATTR_HEADER_BYTES || start + length > len(buf) || length - 1 > len(out) {return 0, false}
			copy(out, buf[start:start + length - 1])
			return length - 1, true
		}
		if errno() != EINTR {return 0, false}
	}
	return 0, false
}

// What the child check needs of one directory entry.
@(private)
Child :: struct {
	regular:       bool,
	device, inode: u64,
}

// The calls of the child check, so that a test can fail each release. `user` is
// borrowed for the check.
@(private)
Child_Calls :: struct {
	user:   rawptr,
	// found false with ok true: there is no such name.
	stat:   proc(user: rawptr, dir: i32, name: cstring) -> (child: Child, found, ok: bool),
	// The spelling stored in the directory entry.
	stored: proc(user: rawptr, dir: i32, name: cstring, out: []u8) -> (n: int, ok: bool),
	// An owned read descriptor, or -1. missing: the name went away.
	open:   proc(user: rawptr, dir: i32, name: cstring) -> (fd: i32, missing: bool),
	// The descriptor is the entry that `stat` described.
	same:   proc(user: rawptr, fd: i32, child: Child) -> bool,
	acl:    proc(user: rawptr, fd: i32) -> Root_Failure,
	// Tried once: after a failure the state of the descriptor is unspecified.
	close:  proc(user: rawptr, fd: i32) -> bool,
}

@(private)
real_child_calls :: proc() -> Child_Calls {
	stat :: proc(user: rawptr, dir: i32, name: cstring) -> (Child, bool, bool) {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) != .OK {
			return {}, false, posix.errno() == .ENOENT
		}
		regular := u32(transmute(posix._mode_t)st.st_mode) & 0o170000 == 0o100000
		return Child{regular = regular, device = u64(st.st_dev), inode = u64(st.st_ino)}, true, true
	}
	stored :: proc(user: rawptr, dir: i32, name: cstring, out: []u8) -> (int, bool) {
		return stored_name(dir, name, out)
	}
	open :: proc(user: rawptr, dir: i32, name: cstring) -> (i32, bool) {
		fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .NONBLOCK, .CLOEXEC}))
		if fd < 0 {return -1, posix.errno() == .ENOENT}
		return fd, false
	}
	same :: proc(user: rawptr, fd: i32, child: Child) -> bool {
		st: posix.stat_t
		return posix.fstat(posix.FD(fd), &st) == .OK && u64(st.st_ino) == child.inode && u64(st.st_dev) == child.device
	}
	acl :: proc(user: rawptr, fd: i32) -> Root_Failure {
		return fd_acl(fd)
	}
	close :: proc(user: rawptr, fd: i32) -> bool {
		return posix.close(posix.FD(fd)) == .OK
	}
	return Child_Calls{stat = stat, stored = stored, open = open, same = same, acl = acl, close = close}
}

// Each existing child has its exact stored spelling and, when it is a regular file, no
// ACL. Its descriptor is released before the next name. An earlier refusal stands; a
// release that fails refuses by itself.
@(private)
check_children :: proc(calls: Child_Calls, fd: i32, names: []string) -> Root_Failure {
	for name in names {
		nbuf: [anydoc.MAX_NAME_BYTES + 1]u8
		copy(nbuf[:], name)
		cname := cstring(&nbuf[0])
		child, found, ok := calls.stat(calls.user, fd, cname)
		if !ok {return .Indeterminate}
		if !found {continue} // missing: normal per-item handling
		// Exact stored spelling, never a case or normalization alias.
		stored: [anydoc.MAX_NAME_BYTES + 1]u8
		n, named := calls.stored(calls.user, fd, cname, stored[:])
		if !named {return .Indeterminate}
		if string(stored[:n]) != name {return .Alias}
		// Only regular files are opened (never a device or FIFO) and never read.
		if !child.regular {continue}
		cfd, missing := calls.open(calls.user, fd, cname)
		if cfd < 0 {
			if missing {continue}
			return .Indeterminate
		}
		f := calls.acl(calls.user, cfd) if calls.same(calls.user, cfd, child) else Root_Failure.Indeterminate
		released := calls.close(calls.user, cfd)
		if f != .None {return f}
		if !released {return .Indeterminate}
	}
	return .None
}

@(private)
host_check_children :: proc(ctx: rawptr, fd: i32, names: []string) -> Root_Failure {
	return check_children(real_child_calls(), fd, names)
}

// Installs one signal disposition. `user` is borrowed for the call.
@(private)
Signal_Calls :: struct {
	user:    rawptr,
	// 0 when the disposition is installed.
	install: proc(user: rawptr, sig: c.int, handler: uintptr) -> c.int,
}

@(private)
real_signal_calls :: proc() -> Signal_Calls {
	install :: proc(user: rawptr, sig: c.int, handler: uintptr) -> c.int {
		act := Sigaction {
			handler = handler,
		}
		return c_sigaction(sig, &act, nil)
	}
	return Signal_Calls{install = install}
}

// SIGINT is latched only now: a signal before this point ends the process by default
// action with nothing on stdout. Without the latch the converter does not run.
@(private)
run_latched :: proc(
	signals: Signal_Calls,
	guard: Guard_Calls,
	convert: Convert,
	req: ^anydoc.Request,
	grant: ^local.Grant,
	probe: ^local.Probe,
	allocator: runtime.Allocator,
) -> (
	anydoc.Batch,
	anydoc.Reject,
	Run_Failure,
) {
	if signals.install(signals.user, SIGINT, transmute(uintptr)on_sigint) != 0 {return {}, .None, .Signal}
	return run_guarded(guard, convert, req, grant, probe, allocator)
}

@(private)
host_run :: proc(ctx: rawptr, req: ^anydoc.Request, fd: i32, allocator: runtime.Allocator) -> (anydoc.Batch, anydoc.Reject, Run_Failure) {
	grant := local.Grant {
		dir  = fd,
		read = true,
	}
	probe := local.Probe {
		cancelled = probe_cancelled,
	}
	return run_latched(real_signal_calls(), real_guard_calls(), local.run, req, &grant, &probe, allocator)
}

@(private)
host_close :: proc(ctx: rawptr, fd: i32) -> bool {
	return posix.close(posix.FD(fd)) == .OK
}

// All bytes or false. Short writes and EINTR are retried; EAGAIN and every other
// error stop. SIGPIPE is ignored, so a closed pipe is a write error.
@(private)
write_all :: proc(fd: c.int, data: []u8) -> bool {
	done := 0
	for done < len(data) {
		n := c_write(fd, raw_data(data[done:]), c.size_t(len(data) - uint(done)))
		if n > 0 {
			done += int(n)
			continue
		}
		if n < 0 && errno() == EINTR {continue}
		return false
	}
	return true
}

@(private)
host_write_out :: proc(ctx: rawptr, data: []u8) -> bool {
	return write_all(STDOUT_FD, data)
}

@(private)
host_write_err :: proc(ctx: rawptr, text: string) {
	_ = write_all(STDERR_FD, transmute([]u8)text)
}

real_host :: proc() -> Host {
	return Host {
		open_root      = host_open_root,
		check_children = host_check_children,
		run            = host_run,
		close          = host_close,
		write_out      = host_write_out,
		write_err      = host_write_err,
	}
}

// Without an ignored SIGPIPE a closed pipe would end the process inside a write, so a
// failed installation ends the call before anything is written.
@(private)
process_with :: proc(tail: []string, signals: Signal_Calls, host: Host, allocator: runtime.Allocator) -> int {
	if signals.install(signals.user, SIGPIPE, SIG_IGN) != 0 {return EXIT_FAIL}
	return execute(tail, host, allocator)
}

// `tail` is argv after "document". SIGPIPE is ignored first; nothing else is touched
// before the request is parsed and resolved.
process_main :: proc(tail: []string) -> int {
	return process_with(tail, real_signal_calls(), real_host(), context.allocator)
}
