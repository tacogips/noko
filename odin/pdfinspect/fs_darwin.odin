#+build darwin
package pdfinspect

// The real filesystem table. Every operation is descriptor relative and every
// open uses O_NOFOLLOW. Names come from this package only and are copied to
// a NUL terminated stack buffer. Nothing here reads the environment, starts a
// process or touches a path outside the granted directory.

import "core:c"

foreign import libc "system:c"

@(private) O_RDONLY    :: 0x0000
@(private) O_WRONLY    :: 0x0001
@(private) O_NONBLOCK  :: 0x0004
@(private) O_NOFOLLOW  :: 0x0100
@(private) O_CREAT     :: 0x0200
@(private) O_EXCL      :: 0x0800
@(private) O_NOCTTY    :: 0x20000
@(private) O_DIRECTORY :: 0x100000
@(private) O_CLOEXEC   :: 0x01000000
@(private) AT_FDCWD    :: -2
@(private) AT_NOFOLLOW :: 0x0020
@(private) AT_REMOVEDIR :: 0x0080
@(private) RENAME_EXCL :: 0x4
@(private) S_IFMT      :: 0o170000
@(private) S_IFREG     :: 0o100000
@(private) S_IFDIR     :: 0o040000
// A staged name may have been replaced, by a FIFO too: the reopen never blocks.
@(private) READ_FLAGS  :: O_RDONLY | O_NOFOLLOW | O_NONBLOCK

@(private) E_PERM    :: 1
@(private) E_NOENT   :: 2
@(private) E_INTR    :: 4
@(private) E_ACCES   :: 13
@(private) E_EXIST   :: 17
@(private) E_NOTDIR  :: 20
@(private) E_NOTSUP  :: 45
@(private) E_LOOP    :: 62
@(private) E_INVAL   :: 22

@(private)
Native_Stat :: struct #align(8) {
	dev:     i32,
	mode:    u16,
	nlink:   u16,
	ino:     u64,
	uid:     u32,
	gid:     u32,
	rdev:    i32,
	pad:     i32,
	times:   [8]i64,
	size:    i64,
	blocks:  i64,
	blksize: i32,
	flags:   u32,
	gen:     u32,
	lspare:  i32,
	qspare:  [2]i64,
}

#assert(size_of(Native_Stat) == 144)

@(private)
Native_Dirent :: struct {
	ino:     u64,
	seekoff: u64,
	reclen:  u16,
	namlen:  u16,
	kind:    u8,
	name:    [1024]u8,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	fs_errno :: proc() -> ^c.int ---
	@(private, link_name = "openat$NOCANCEL")
	fs_openat :: proc(dir: c.int, path: cstring, flags: c.int, #c_vararg mode: ..c.int) -> c.int ---
	@(private, link_name = "close$NOCANCEL")
	fs_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "read$NOCANCEL")
	fs_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write$NOCANCEL")
	fs_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "mkdirat")
	fs_mkdirat :: proc(dir: c.int, path: cstring, mode: u16) -> c.int ---
	@(private, link_name = "unlinkat")
	fs_unlinkat :: proc(dir: c.int, path: cstring, flags: c.int) -> c.int ---
	@(private, link_name = "renameatx_np")
	fs_renameatx :: proc(from_dir: c.int, from: cstring, to_dir: c.int, to: cstring, flags: c.uint) -> c.int ---
	@(private, link_name = "fchmod")
	fs_fchmod :: proc(fd: c.int, mode: u16) -> c.int ---
	@(private, link_name = "geteuid")
	fs_geteuid :: proc() -> u32 ---
	@(private, link_name = "dup")
	fs_dup :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "fdopendir")
	fs_fdopendir :: proc(fd: c.int) -> rawptr ---
	@(private, link_name = "readdir")
	fs_readdir :: proc(dir: rawptr) -> ^Native_Dirent ---
	@(private, link_name = "closedir")
	fs_closedir :: proc(dir: rawptr) -> c.int ---
}

when ODIN_ARCH == .arm64 {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat")
		fs_fstat :: proc(fd: c.int, buf: ^Native_Stat) -> c.int ---
		@(private, link_name = "fstatat")
		fs_fstatat :: proc(dir: c.int, path: cstring, buf: ^Native_Stat, flags: c.int) -> c.int ---
	}
} else {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat$INODE64")
		fs_fstat :: proc(fd: c.int, buf: ^Native_Stat) -> c.int ---
		@(private, link_name = "fstatat$INODE64")
		fs_fstatat :: proc(dir: c.int, path: cstring, buf: ^Native_Stat, flags: c.int) -> c.int ---
	}
}

@(private)
cname :: proc(buf: []u8, name: string) -> (cstring, bool) {
	if len(name) == 0 || len(name) >= len(buf) {
		return nil, false
	}
	for k in 0 ..< len(name) {
		if name[k] == 0 {
			return nil, false
		}
		buf[k] = name[k]
	}
	buf[len(name)] = 0
	return cstring(raw_data(buf)), true
}

@(private)
map_errno :: proc(e: c.int) -> Fs_Err {
	switch e {
	case E_NOENT:
		return .Missing
	case E_EXIST:
		return .Exists
	case E_ACCES, E_PERM, E_LOOP, E_NOTDIR:
		return .Denied
	case E_NOTSUP, E_INVAL:
		return .Unsupported
	}
	return .Io
}

@(private)
open_at :: proc(dir: c.int, name: string, flags: c.int) -> (i32, Fs_Err) {
	buf: [1024]u8
	cs, ok := cname(buf[:], name)
	if !ok {
		return -1, .Denied
	}
	for {
		fd := fs_openat(dir, cs, flags | O_CLOEXEC | O_NOCTTY)
		if fd >= 0 {
			return i32(fd), .None
		}
		if fs_errno()^ != E_INTR {
			return -1, map_errno(fs_errno()^)
		}
	}
}

@(private)
real_open_root :: proc(ctx: rawptr, path: string) -> (fd: i32, err: Fs_Err) {
	if !grant_path_ok(path) {
		return -1, .Denied
	}
	cur, oerr := open_at(AT_FDCWD, "/", O_RDONLY | O_DIRECTORY)
	if oerr != .None {
		return -1, oerr
	}
	start := 1
	for k in 1 ..= len(path) {
		if k == len(path) || path[k] == '/' {
			next, nerr := open_at(c.int(cur), path[start:k], O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
			_ = fs_close(c.int(cur))
			if nerr != .None {
				return -1, nerr
			}
			cur = next
			start = k + 1
		}
	}
	return cur, .None
}

@(private)
to_info :: proc(st: Native_Stat) -> Stat_Info {
	kind := File_Kind.Other
	switch u32(st.mode) & S_IFMT {
	case S_IFREG:
		kind = .Regular
	case S_IFDIR:
		kind = .Dir
	}
	return Stat_Info {
		kind = kind,
		dev = u64(u32(st.dev)),
		ino = st.ino,
		size = u64(max(st.size, 0)),
		nlink = u32(st.nlink),
		uid = st.uid,
		mode = u32(st.mode) & 0o7777,
	}
}

@(private)
real_stat :: proc(ctx: rawptr, fd: i32) -> (Stat_Info, Fs_Err) {
	st: Native_Stat
	if fs_fstat(c.int(fd), &st) != 0 {
		return {}, map_errno(fs_errno()^)
	}
	return to_info(st), .None
}

@(private)
real_euid :: proc(ctx: rawptr) -> u32 {
	return fs_geteuid()
}

@(private)
real_exists :: proc(ctx: rawptr, dir: i32, name: string) -> (bool, Fs_Err) {
	buf: [1024]u8
	cs, ok := cname(buf[:], name)
	if !ok {
		return false, .Denied
	}
	st: Native_Stat
	if fs_fstatat(c.int(dir), cs, &st, AT_NOFOLLOW) == 0 {
		return true, .None
	}
	if fs_errno()^ == E_NOENT {
		return false, .None
	}
	return false, map_errno(fs_errno()^)
}

// The system calls a creation is made of, so that a test can fail below `Fs`.
// `mkdir`, `chmod`, `unlink` and the second result of `open` are 0 or an errno.
// `named` says that `name` still is the entry `fd` holds. `user` is borrowed
// for the call.
Make_Calls :: struct {
	user:   rawptr,
	mkdir:  proc(user: rawptr, dir: c.int, name: cstring) -> c.int,
	open:   proc(user: rawptr, dir: c.int, name: cstring, flags: c.int) -> (fd: c.int, errno: c.int),
	chmod:  proc(user: rawptr, fd: c.int, mode: u16) -> c.int,
	named:  proc(user: rawptr, fd, dir: c.int, name: cstring) -> bool,
	unlink: proc(user: rawptr, dir: c.int, name: cstring, flags: c.int) -> c.int,
	close:  proc(user: rawptr, fd: c.int),
}

// Removes a created entry only while its name is still what `fd` holds. False
// means the entry may remain.
@(private)
remove_held :: proc(calls: Make_Calls, fd, dir: c.int, name: cstring, flags: c.int) -> bool {
	if !calls.named(calls.user, fd, dir, name) {
		return false
	}
	e := calls.unlink(calls.user, dir, name, flags)
	return e == 0 || e == E_NOENT
}

// Creates the private directory `name`. `residue` is separate from `err`: it
// says that the call failed and could not take back what it had made.
make_dir_with :: proc(calls: Make_Calls, dir: i32, name: string) -> (fd: i32, err: Fs_Err, residue: bool) {
	buf: [1024]u8
	cs, ok := cname(buf[:], name)
	if !ok {
		return -1, .Denied, false
	}
	if e := calls.mkdir(calls.user, c.int(dir), cs); e != 0 {
		return -1, map_errno(e), false // nothing was made, and the name is not ours
	}
	held, oe := calls.open(calls.user, c.int(dir), cs, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NOCTTY)
	if oe != 0 {
		// Without a descriptor nothing says the entry under the name is still
		// the one made here, so it stays, whatever the errno.
		return -1, map_errno(oe), true
	}
	if calls.chmod(calls.user, held, 0o700) != 0 {
		residue = !remove_held(calls, held, c.int(dir), cs, AT_REMOVEDIR)
		calls.close(calls.user, held)
		return -1, .Io, residue
	}
	return i32(held), .None, false
}

// Creates the private file `name`, which must not exist.
create_file_with :: proc(calls: Make_Calls, dir: i32, name: string) -> (fd: i32, err: Fs_Err, residue: bool) {
	buf: [1024]u8
	cs, ok := cname(buf[:], name)
	if !ok {
		return -1, .Denied, false
	}
	held, oe := calls.open(calls.user, c.int(dir), cs, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_NOCTTY)
	if oe != 0 {
		return -1, map_errno(oe), false
	}
	if calls.chmod(calls.user, held, 0o600) != 0 {
		residue = !remove_held(calls, held, c.int(dir), cs, 0)
		calls.close(calls.user, held)
		return -1, .Io, residue
	}
	return i32(held), .None, false
}

@(private)
call_mkdir :: proc(user: rawptr, dir: c.int, name: cstring) -> c.int {
	return 0 if fs_mkdirat(dir, name, 0o700) == 0 else fs_errno()^
}

// An exclusive create is tried once. Only an open of an existing entry is
// repeated after an interruption.
@(private)
call_open :: proc(user: rawptr, dir: c.int, name: cstring, flags: c.int) -> (c.int, c.int) {
	for {
		fd := fs_openat(dir, name, flags, c.int(0o600))
		if fd >= 0 {
			return fd, 0
		}
		e := fs_errno()^
		if e != E_INTR || flags & O_CREAT != 0 {
			return -1, e
		}
	}
}

@(private)
call_chmod :: proc(user: rawptr, fd: c.int, mode: u16) -> c.int {
	return 0 if fs_fchmod(fd, mode) == 0 else fs_errno()^
}

@(private)
call_named :: proc(user: rawptr, fd, dir: c.int, name: cstring) -> bool {
	held, there: Native_Stat
	if fs_fstat(fd, &held) != 0 || fs_fstatat(dir, name, &there, AT_NOFOLLOW) != 0 {
		return false
	}
	return held.dev == there.dev && held.ino == there.ino
}

@(private)
call_unlink :: proc(user: rawptr, dir: c.int, name: cstring, flags: c.int) -> c.int {
	return 0 if fs_unlinkat(dir, name, flags) == 0 else fs_errno()^
}

@(private)
call_close :: proc(user: rawptr, fd: c.int) {
	_ = fs_close(fd)
}

@(private)
real_make_calls :: proc() -> Make_Calls {
	return Make_Calls{mkdir = call_mkdir, open = call_open, chmod = call_chmod, named = call_named, unlink = call_unlink, close = call_close}
}

@(private)
real_mkdir :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, Fs_Err, bool) {
	return make_dir_with(real_make_calls(), dir, name)
}

@(private)
real_create :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, Fs_Err, bool) {
	return create_file_with(real_make_calls(), dir, name)
}

@(private)
real_open_read_with :: proc(open: proc(dir: c.int, name: string, flags: c.int) -> (i32, Fs_Err), dir: i32, name: string) -> (i32, Fs_Err) {
	return open(c.int(dir), name, READ_FLAGS)
}

@(private)
real_open_read :: proc(ctx: rawptr, dir: i32, name: string) -> (i32, Fs_Err) {
	return real_open_read_with(open_at, dir, name)
}

// The entry itself: a link is not followed.
@(private)
real_stat_at :: proc(ctx: rawptr, dir: i32, name: string) -> (Stat_Info, Fs_Err) {
	buf: [1024]u8
	cs, ok := cname(buf[:], name)
	if !ok {
		return {}, .Denied
	}
	st: Native_Stat
	if fs_fstatat(c.int(dir), cs, &st, AT_NOFOLLOW) != 0 {
		return {}, map_errno(fs_errno()^)
	}
	return to_info(st), .None
}

@(private)
real_write :: proc(ctx: rawptr, fd: i32, data: []u8) -> (int, Fs_Err) {
	for {
		n := fs_write(c.int(fd), raw_data(data), uint(len(data)))
		if n >= 0 {
			return n, .None
		}
		if fs_errno()^ != E_INTR {
			return 0, .Io
		}
	}
}

@(private)
real_read :: proc(ctx: rawptr, fd: i32, buf: []u8) -> (int, Fs_Err) {
	for {
		n := fs_read(c.int(fd), raw_data(buf), uint(len(buf)))
		if n >= 0 {
			return n, .None
		}
		if fs_errno()^ != E_INTR {
			return 0, .Io
		}
	}
}

@(private)
real_close :: proc(ctx: rawptr, fd: i32) -> Fs_Err {
	if fs_close(c.int(fd)) != 0 {
		return .Io
	}
	return .None
}

// The system calls a directory listing is made of, so that a test can fail
// below `Fs`. `read` returns the errno with a nil entry, 0 at the end. `user`
// is borrowed for the call.
@(private)
Dir_Calls :: struct {
	user:      rawptr,
	dup:       proc(user: rawptr, fd: c.int) -> c.int,
	fdopendir: proc(user: rawptr, fd: c.int) -> rawptr,
	read:      proc(user: rawptr, dir: rawptr) -> (entry: ^Native_Dirent, errno: c.int),
	closedir:  proc(user: rawptr, dir: rawptr) -> c.int,
	close:     proc(user: rawptr, fd: c.int),
}

@(private)
dir_dup :: proc(user: rawptr, fd: c.int) -> c.int {
	return fs_dup(fd)
}

@(private)
dir_open_stream :: proc(user: rawptr, fd: c.int) -> rawptr {
	return fs_fdopendir(fd)
}

@(private)
dir_read :: proc(user: rawptr, dir: rawptr) -> (^Native_Dirent, c.int) {
	fs_errno()^ = 0
	e := fs_readdir(dir)
	return e, fs_errno()^ if e == nil else 0
}

@(private)
dir_close_stream :: proc(user: rawptr, dir: rawptr) -> c.int {
	return fs_closedir(dir)
}

@(private)
dir_close :: proc(user: rawptr, fd: c.int) {
	_ = fs_close(fd)
}

@(private)
scan_entries :: proc(calls: Dir_Calls, handle: rawptr, visit: Visit, user: rawptr) -> Fs_Err {
	for {
		e, errno := calls.read(calls.user, handle)
		if e == nil {
			return .Io if errno != 0 else .None
		}
		n := int(e.namlen)
		if n > len(e.name) {
			return .Io
		}
		if !visit(user, string(e.name[:n])) {
			return .Io
		}
	}
}

// Lists `dir` through a duplicate of it. The duplicate belongs to the stream
// once `fdopendir` has taken it, and the stream is closed exactly once. A
// listing whose stream does not close is a failed listing.
@(private)
entries_with :: proc(calls: Dir_Calls, dir: i32, visit: Visit, user: rawptr) -> Fs_Err {
	d := calls.dup(calls.user, c.int(dir))
	if d < 0 {
		return .Io
	}
	handle := calls.fdopendir(calls.user, d)
	if handle == nil {
		calls.close(calls.user, d)
		return .Io
	}
	err := scan_entries(calls, handle, visit, user)
	// The scan judged its errno already; the close cannot overwrite it.
	if calls.closedir(calls.user, handle) != 0 {
		return .Io
	}
	return err
}

@(private)
real_entries :: proc(ctx: rawptr, dir: i32, visit: Visit, user: rawptr) -> Fs_Err {
	calls := Dir_Calls{dup = dir_dup, fdopendir = dir_open_stream, read = dir_read, closedir = dir_close_stream, close = dir_close}
	return entries_with(calls, dir, visit, user)
}

@(private)
real_rename_excl :: proc(ctx: rawptr, dir: i32, from, to: string) -> Fs_Err {
	b1, b2: [1024]u8
	c1, ok1 := cname(b1[:], from)
	c2, ok2 := cname(b2[:], to)
	if !ok1 || !ok2 {
		return .Denied
	}
	if fs_renameatx(c.int(dir), c1, c.int(dir), c2, RENAME_EXCL) != 0 {
		return map_errno(fs_errno()^)
	}
	return .None
}

@(private)
real_unlink :: proc(ctx: rawptr, dir: i32, name: string) -> Fs_Err {
	buf: [1024]u8
	cs, ok := cname(buf[:], name)
	if !ok {
		return .Denied
	}
	if fs_unlinkat(c.int(dir), cs, 0) != 0 {
		return map_errno(fs_errno()^)
	}
	return .None
}

@(private)
real_rmdir :: proc(ctx: rawptr, dir: i32, name: string) -> Fs_Err {
	buf: [1024]u8
	cs, ok := cname(buf[:], name)
	if !ok {
		return .Denied
	}
	if fs_unlinkat(c.int(dir), cs, AT_REMOVEDIR) != 0 {
		return map_errno(fs_errno()^)
	}
	return .None
}

@(private)
real_cancelled :: proc(ctx: rawptr) -> bool {
	return false
}

real_fs :: proc() -> Fs {
	return Fs {
		open_root = real_open_root,
		stat = real_stat,
		euid = real_euid,
		stat_at = real_stat_at,
		exists = real_exists,
		mkdir = real_mkdir,
		create = real_create,
		open_read = real_open_read,
		write = real_write,
		read = real_read,
		close = real_close,
		entries = real_entries,
		rename_excl = real_rename_excl,
		unlink = real_unlink,
		rmdir = real_rmdir,
		cancelled = real_cancelled,
	}
}
