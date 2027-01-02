#+build darwin
package localconfig

// Private descriptor I/O. Directories are walked from "/" with no-follow
// descriptors and an exact kernel spelling check at every prefix; ROOT, the
// profile and existing data directories must be 0700, effectively owned and
// ACL-free; the settings file must be a single-link 0600 regular file with the
// same owner. Reads never create anything. Handles close on every exit.

import "base:intrinsics"
import libc "core:c"
import "core:sys/posix"

foreign import lc_libc "system:c"

@(default_calling_convention = "c")
foreign lc_libc {
	@(private, link_name = "__error")
	lc_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	lc_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	lc_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "renameatx_np")
	lc_renameatx :: proc(from_fd: i32, from: cstring, to_fd: i32, to: cstring, flags: u32) -> i32 ---
	@(private, link_name = "flock")
	lc_flock :: proc(fd: i32, operation: i32) -> i32 ---
	@(private, link_name = "usleep")
	lc_usleep :: proc(us: libc.uint) -> libc.int ---
}

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
EEXIST :: 17
@(private)
ENOTDIR :: 20
@(private)
EWOULDBLOCK :: 35
@(private)
ELOOP :: 62 // Darwin ELOOP
@(private)
RENAME_EXCL :: 4
@(private)
MODE_DIR_PRIVATE :: 0o040700
@(private)
MODE_FILE_PRIVATE :: 0o100600

// Fault injection exists only in builds that define LOCALCONFIG_FAULTS.
FAULTS :: #config(LOCALCONFIG_FAULTS, false)

Fault :: enum u8 {
	None,
	Create, // staging create
	Write, // short write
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
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
meta_of :: proc(s: posix.stat_t) -> (m: Meta, ok: bool) {
	if s.st_size < 0 {return {}, false}
	return Meta{
			device = u64(u32(s.st_dev)),
			inode = u64(s.st_ino),
			links = u64(s.st_nlink),
			size = u64(s.st_size),
			uid = u32(s.st_uid),
			mode = u32(transmute(posix._mode_t)s.st_mode),
		},
		true
}

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	if fd < 0 {return {}, false}
	for attempt in 0 ..= 16 {
		s: posix.stat_t
		if posix.fstat(posix.FD(fd), &s) == .OK {return meta_of(s)}
		if lc_errno()^ != EINTR || attempt == 16 {return {}, false}
	}
	return {}, false
}

// found=false with ok=true means the name does not exist.
@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, ok: bool, found: bool) {
	for attempt in 0 ..= 16 {
		s: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &s, {.SYMLINK_NOFOLLOW}) == .OK {
			mm, mok := meta_of(s)
			return mm, mok, true
		}
		err := lc_errno()^
		if err == ENOENT {return {}, true, false}
		if err != EINTR || attempt == 16 {return {}, false, false}
	}
	return {}, false, false
}

@(private)
Cname :: struct {
	buf: [128]u8,
	ok:  bool,
}

@(private)
cname :: proc(name: string) -> Cname {
	c: Cname
	if len(name) == 0 || len(name) >= len(c.buf) {return c}
	copy(c.buf[:], name)
	c.ok = true
	return c
}

@(private)
cptr :: proc(c: ^Cname) -> cstring {
	return cstring(&c.buf[0])
}

@(private)
fd_acl_private :: proc(fd: i32) -> bool {
	if fd < 0 {return false}
	for attempt in 0 ..= 16 {
		acl := lc_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
		if acl != nil {
			lc_acl_free(acl)
			return false
		}
		err := lc_errno()^
		if err == ENOENT {return true}
		if err != EINTR || attempt == 16 {return false}
	}
	return false
}

// The kernel-reported path of the descriptor equals want byte for byte.
@(private)
getpath_equals :: proc(fd: i32, want: string) -> bool {
	if fd < 0 || len(want) == 0 || len(want) >= 1024 {return false}
	path: [1024]u8
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 {return false}
	n := 0
	for n < len(path) && path[n] != 0 {n += 1}
	if n == len(path) || n != len(want) {return false}
	for i in 0 ..< n {
		if path[i] != want[i] {return false}
	}
	return true
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {posix.close(posix.FD(fd))}
}

@(private)
dir_private :: proc(fd: i32) -> (Meta, bool) {
	m, ok := fd_meta(fd)
	if !ok || m.inode == 0 || m.mode != MODE_DIR_PRIVATE || m.uid != u32(posix.geteuid()) || !fd_acl_private(fd) {
		return {}, false
	}
	return m, true
}

@(private)
open_error :: proc() -> Reason {
	switch lc_errno()^ {
	case ENOENT: return .Missing
	case ELOOP, ENOTDIR: return .Unsafe
	}
	return .IO
}

// Walk ROOT from "/" and return a pinned private directory descriptor.
@(private)
walk_private_dir :: proc(root: string) -> (fd: i32, dev: u64, r: Reason) {
	if !valid_root(root) {return -1, 0, .Bad_Locator}
	cur := i32(posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if cur < 0 {return -1, 0, .IO}
	keep := false
	defer if !keep {close_fd(cur)}
	start := 1
	for start < len(root) {
		end := start
		for end < len(root) && root[end] != '/' {end += 1}
		c := cname(root[start:end])
		if !c.ok {return -1, 0, .Unsafe}
		next := i32(posix.openat(posix.FD(cur), cptr(&c), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
		if next < 0 {return -1, 0, open_error()}
		if !getpath_equals(next, root[:end]) {
			close_fd(next)
			return -1, 0, .Unsafe
		}
		close_fd(cur)
		cur = next
		start = end + 1
	}
	m, ok := dir_private(cur)
	if !ok || !getpath_equals(cur, root) {return -1, 0, .Unsafe}
	keep = true
	return cur, m.device, .None
}

// Open and verify a child directory by name. With fix_mode the descriptor was
// just created by this process and its mode is set to 0700 first.
@(private)
open_child_dir :: proc(parent: i32, parent_dev: u64, name: string, full: string, fix_mode: bool) -> (fd: i32, r: Reason) {
	cn := cname(name)
	if !cn.ok {return -1, .Unsafe}
	h := i32(posix.openat(posix.FD(parent), cptr(&cn), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if h < 0 {return -1, open_error()}
	keep := false
	defer if !keep {close_fd(h)}
	if fix_mode && posix.fchmod(posix.FD(h), transmute(posix.mode_t)u16(0o700)) != .OK {return -1, .IO}
	m, ok := dir_private(h)
	if !ok || m.device != parent_dev || !getpath_equals(h, full) {return -1, .Unsafe}
	nm, nok, found := named_meta(parent, cptr(&cn))
	if !found || !nok || nm.inode != m.inode || nm.device != m.device {return -1, .Unsafe}
	keep = true
	return h, .None
}

@(private)
Profile :: struct {
	root, dir: i32,
	device:    u64,
	path_buf:  [MAX_PATH_BYTES + 1]u8,
	path_n:    int,
}

@(private)
profile_path :: proc(p: ^Profile) -> string {
	return string(p.path_buf[:p.path_n])
}

@(private)
profile_close :: proc(p: ^Profile) {
	close_fd(p.dir)
	close_fd(p.root)
	p.dir, p.root = -1, -1
}

// Open ROOT and ROOT/NAME for an existing profile. Never creates.
@(private)
open_profile :: proc(loc: ^Locator, p: ^Profile) -> Reason {
	p.root, p.dir = -1, -1
	if !loc.valid {return .Bad_Locator}
	rfd, dev, r := walk_private_dir(locator_root(loc))
	if r != .None {return r}
	p.root = rfd
	p.device = dev
	full, ok := join_path(p.path_buf[:], locator_root(loc), locator_name(loc), "")
	if !ok {
		profile_close(p)
		return .Bad_Locator
	}
	p.path_n = len(full)
	dfd, r2 := open_child_dir(rfd, dev, locator_name(loc), full, false)
	if r2 != .None {
		profile_close(p)
		return r2
	}
	p.dir = dfd
	return .None
}

@(private)
read_fd_exact :: proc(fd: i32, dst: []u8) -> (int, bool) {
	done, interrupted := 0, 0
	for done < len(dst) {
		want: int = len(dst) - done
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), uint(want))
		if n < 0 {
			if lc_errno()^ != EINTR || interrupted >= 16 {return done, false}
			interrupted += 1
			continue
		}
		if n == 0 {break}
		done += int(n)
		interrupted = 0
	}
	return done, true
}

@(private)
write_fd_all :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(data) {
		want: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), uint(want))
		if n < 0 {
			if lc_errno()^ != EINTR || interrupted >= 16 {return false}
			interrupted += 1
			continue
		}
		if n == 0 {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

@(private)
file_private :: proc(fd: i32, dev: u64) -> (Meta, bool) {
	m, ok := fd_meta(fd)
	if !ok || m.mode != MODE_FILE_PRIVATE || m.links != 1 || m.uid != u32(posix.geteuid()) || m.device != dev || !fd_acl_private(fd) {
		return {}, false
	}
	return m, true
}

// Does the settings name exist at all, of any type?
@(private)
settings_present :: proc(p: ^Profile) -> (present: bool, r: Reason) {
	c := cname(SETTINGS_NAME)
	_, ok, found := named_meta(p.dir, cptr(&c))
	if !ok {return false, .IO}
	return found, .None
}

// How many complete reads a reader makes while writers keep replacing the file.
@(private)
SETTINGS_READS :: 8

// The steps of one read at which a test lets a second writer act.
@(private)
Read_Point :: enum u8 {
	Before_Open,
	Opened,
	Before_Read,
	After_Read,
}

when ODIN_TEST {
	@(private, thread_local)
	read_seam: proc(point: Read_Point)
}

@(private)
read_reached :: proc(point: Read_Point) {
	when ODIN_TEST {
		if read_seam != nil {read_seam(point)}
	}
}

// Proof that another file was renamed over the opened one: the opened file has no
// link left and the name binds a different file.
@(private)
replaced :: proc(dir: i32, name: ^Cname, fd: i32) -> bool {
	held, ok := fd_meta(fd)
	if !ok || held.links != 0 {return false}
	now, nok, found := named_meta(dir, cptr(name))
	return nok && found && (now.inode != held.inode || now.device != held.device)
}

// Admit the settings file: check, bounded nonblocking no-follow read, and an
// unchanged-binding verification. Missing never creates. A read that a publication
// overtook is made again from the start, so the result is one complete revision,
// or .Busy when every attempt was overtaken. No lock is taken.
@(private)
read_settings :: proc(p: ^Profile) -> (s: Settings, r: Reason) {
	for _ in 0 ..< SETTINGS_READS {
		moved: bool
		s, r, moved = read_settings_once(p)
		if !moved {return}
	}
	return {}, .Busy
}

@(private = "file")
read_settings_once :: proc(p: ^Profile) -> (s: Settings, r: Reason, moved: bool) {
	c := cname(SETTINGS_NAME)
	_, ok, found := named_meta(p.dir, cptr(&c))
	if !ok {return {}, .IO, false}
	if !found {return {}, .Missing, false}
	read_reached(.Before_Open)
	fd := i32(posix.openat(posix.FD(p.dir), cptr(&c), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return {}, open_error(), false}
	defer close_fd(fd)
	read_reached(.Opened)
	m, pok := file_private(fd, p.device)
	if !pok {return {}, .Unsafe, replaced(p.dir, &c, fd)}
	nm, nok, nfound := named_meta(p.dir, cptr(&c))
	if !nok || !nfound || nm.inode != m.inode || nm.device != m.device {return {}, .Unsafe, replaced(p.dir, &c, fd)}
	if m.size == 0 || m.size > MAX_SETTINGS_BYTES {return {}, .Invalid, false}
	buf: [MAX_SETTINGS_BYTES + 1]u8
	read_reached(.Before_Read)
	n, rok := read_fd_exact(fd, buf[:m.size + 1])
	read_reached(.After_Read)
	if !rok {return {}, .IO, false}
	if u64(n) != m.size {return {}, .Unsafe, false} // changed while reading
	m2, ok2 := fd_meta(fd)
	nm2, nok2, nfound2 := named_meta(p.dir, cptr(&c))
	if !ok2 || m2.size != m.size || m2.inode != m.inode || !nok2 || !nfound2 || nm2.inode != m.inode || nm2.links != 1 {
		return {}, .Unsafe, replaced(p.dir, &c, fd)
	}
	s, r = parse_settings(buf[:n])
	return
}

@(private)
lock_profile :: proc(p: ^Profile, lock_attempts := 400) -> Reason {
	for _ in 0 ..< lock_attempts {
		if lc_flock(p.dir, 2 | 4) == 0 {return .None} // LOCK_EX | LOCK_NB
		err := lc_errno()^
		if err == EINTR {continue}
		if err != EWOULDBLOCK {return .IO}
		if lock_attempts > 1 {lc_usleep(5000)}
	}
	return .Busy
}

@(private)
fullsync :: proc(fd: i32) -> bool {
	return posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0
}

@(private)
unlink_name :: proc(dir: i32, name: ^Cname) {
	_ = posix.unlinkat(posix.FD(dir), cptr(name), {})
}

// One counter names the staging siblings of every publisher in this process. Root
// locks do not serialize it, so a ticket is reserved atomically and formatted
// from the local value. It wraps after 2^32 publications; the exclusive open
// refuses a name that is still present.
@(private)
staging_seq: u32

@(private)
staging_ticket :: proc() -> u32 {
	return intrinsics.atomic_add(&staging_seq, 1) + 1
}

// name, infix, process id and ticket, joined as "<name><infix><pid>.<ticket>".
@(private)
stage_name :: proc(name, infix: string, ticket: u32) -> Cname {
	raw: [96]u8
	pid, seq: [20]u8
	i := copy(raw[:], name)
	i += copy(raw[i:], infix)
	i += copy(raw[i:], format_u64(&pid, u64(posix.getpid())))
	i += copy(raw[i:], ".")
	i += copy(raw[i:], format_u64(&seq, u64(ticket)))
	return cname(string(raw[:i]))
}

// Publish s as the settings file: complete private sibling, sync, recheck
// bindings, atomic rename, directory sync. exclusive refuses an existing
// target. Failure before the rename leaves the target unchanged.
@(private)
publish :: proc(p: ^Profile, s: ^Settings, exclusive: bool) -> Reason {
	image: [MAX_SETTINGS_BYTES]u8
	n := render_settings(s, &image)
	stage: Cname
	fd: i32 = -1
	for _ in 0 ..< 8 {
		stage = stage_name(".settings.", "", staging_ticket())
		if !stage.ok {return .IO}
		if fault_hit(.Create) {return .IO}
		fd = i32(posix.openat(posix.FD(p.dir), cptr(&stage), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {break}
		if lc_errno()^ != EEXIST {return .IO}
	}
	if fd < 0 {return .IO}
	defer close_fd(fd)
	fail :: proc(prof: ^Profile, name: ^Cname, why: Reason) -> Reason {
		unlink_name(prof.dir, name)
		return why
	}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return fail(p, &stage, .IO)}
	if _, ok := file_private(fd, p.device); !ok {return fail(p, &stage, .Unsafe)}
	data := image[:n]
	if fault_hit(.Write) {
		_ = write_fd_all(fd, data[:n / 2])
		return fail(p, &stage, .IO)
	}
	if !write_fd_all(fd, data) {return fail(p, &stage, .IO)}
	if fault_hit(.File_Sync) || posix.fsync(posix.FD(fd)) != .OK || !fullsync(fd) {return fail(p, &stage, .IO)}
	// Recheck: profile directory still the pinned private one, stage still ours.
	if _, ok := dir_private(p.dir); !ok || !getpath_equals(p.dir, profile_path(p)) {return fail(p, &stage, .Unsafe)}
	sm, sok := file_private(fd, p.device)
	nm, nok, nfound := named_meta(p.dir, cptr(&stage))
	if !sok || !nok || !nfound || nm.inode != sm.inode || nm.size != u64(n) {return fail(p, &stage, .Unsafe)}
	target := cname(SETTINGS_NAME)
	if fault_hit(.Rename) {return fail(p, &stage, .IO)}
	if exclusive {
		if lc_renameatx(p.dir, cptr(&stage), p.dir, cptr(&target), RENAME_EXCL) != 0 {
			if lc_errno()^ == EEXIST {return fail(p, &stage, .Exists)}
			return fail(p, &stage, .IO)
		}
	} else if posix.renameat(posix.FD(p.dir), cptr(&stage), posix.FD(p.dir), cptr(&target)) != .OK {
		return fail(p, &stage, .IO)
	}
	if fault_hit(.Dir_Sync) || posix.fsync(posix.FD(p.dir)) != .OK {return .Uncertain}
	return .None
}
