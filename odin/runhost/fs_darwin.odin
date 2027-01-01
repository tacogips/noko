#+build darwin
package runhost

// Host filesystem barriers for the h-IDHEX namespace (source, binding,
// cancel marker, result blobs). Immutable files are created exclusively,
// written with bounded EINTR retries, synced file + F_FULLFSYNC + parent,
// and revalidated by name and metadata before and after I/O. Opening a
// directory or file never follows a final symlink.

import st "../runstore"
import "core:c"
import "core:sys/posix"

foreign import rh_libc "system:c"

@(default_calling_convention = "c")
foreign rh_libc {
	@(private, link_name = "__error")
	rh_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	rh_acl_get_fd :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	rh_acl_free :: proc(acl: rawptr) -> i32 ---
}

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
EEXIST :: 17
@(private)
EBADF :: 9
@(private)
ENOTDIR :: 20
@(private)
ELOOP :: 62 // Darwin ELOOP (40 is Linux ELOOP / Darwin EMSGSIZE)

@(private)
Fullsync_Cmd :: 51

@(private)
meta_of :: proc(s: posix.stat_t) -> (device: u64, inode: u64, links: u64, size: u64, uid: u32, mode: u32, ok: bool) {
	if s.st_size < 0 {
		return 0, 0, 0, 0, 0, 0, false
	}
	return u64(u32(s.st_dev)), u64(s.st_ino), u64(s.st_nlink), u64(s.st_size),
		u32(s.st_uid), u32(transmute(posix._mode_t)s.st_mode), true
}

@(private)
fd_meta :: proc(fd: i32) -> (device: u64, inode: u64, links: u64, size: u64, uid: u32, mode: u32, ok: bool) {
	if fd < 0 {
		return 0, 0, 0, 0, 0, 0, false
	}
	for attempt in 0 ..= 16 {
		s: posix.stat_t
		if posix.fstat(posix.FD(fd), &s) == .OK {
			return meta_of(s)
		}
		if rh_errno()^ != EINTR || attempt == 16 {
			return 0, 0, 0, 0, 0, 0, false
		}
	}
	return 0, 0, 0, 0, 0, 0, false
}

@(private)
named_meta :: proc(dir: i32, name: cstring) -> (device: u64, inode: u64, links: u64, size: u64, uid: u32, mode: u32, ok: bool, exists: bool) {
	if dir < 0 || name == nil {
		return 0, 0, 0, 0, 0, 0, false, false
	}
	for attempt in 0 ..= 16 {
		s: posix.stat_t
		if sys_lstatat(posix.FD(dir), name, &s) == .OK {
			d, i, l, z, u, m, mok := meta_of(s)
			return d, i, l, z, u, m, mok, true
		}
		err := rh_errno()^
		if err == ENOENT {
			return 0, 0, 0, 0, 0, 0, false, false
		}
		if err != EINTR || attempt == 16 {
			return 0, 0, 0, 0, 0, 0, false, false
		}
	}
	return 0, 0, 0, 0, 0, 0, false, false
}

// One lookup of a name: found, or the errno. A test replaces the native one to
// count and to fail.
@(private)
Name_Probe :: #type proc(ctx: rawptr, dir: i32, name: cstring) -> (found: bool, err: i32)

@(private = "file")
native_name_probe :: proc(ctx: rawptr, dir: i32, name: cstring) -> (found: bool, err: i32) {
	s: posix.stat_t
	if sys_lstatat(posix.FD(dir), name, &s) == .OK {return true, 0}
	return false, i32(rh_errno()^)
}

// One no-follow lookup decides a name, a reservation or the cancel marker. Only
// ENOENT means absent. Any entry, even a dangling link, means occupied. A hard
// error is never retried into absence.
@(private)
observe_name :: proc(dir: i32, name: string, probe: Name_Probe = nil, ctx: rawptr = nil) -> Name_State {
	nbuf, ok := name_buffer(name)
	if !ok || dir < 0 {
		return .Unknown
	}
	for _ in 0 ..= 16 {
		look: Name_Probe = native_name_probe
		if probe != nil {look = probe}
		found, err := look(ctx, dir, cname_of(&nbuf))
		if found {
			return .Occupied
		}
		if err == ENOENT {
			return .Absent
		}
		if err != EINTR {
			return .Unknown
		}
	}
	return .Unknown
}

@(private)
file_meta_ok :: proc(mode: u32, links: u64, uid: u32, device: u64, want_device: u64) -> bool {
	return mode == 0o100600 && links == 1 && uid == u32(posix.geteuid()) &&
		device == want_device && want_device != 0
}

@(private)
dir_meta_ok :: proc(mode: u32, uid: u32, device: u64, want_device: u64) -> bool {
	return mode == 0o040700 && uid == u32(posix.geteuid()) &&
		device == want_device && want_device != 0
}

// No extended ACL on an open descriptor. ENOENT means no ACL object;
// any other error is never evidence of privacy (mirrors runstore).
@(private)
fd_acl_private :: proc(fd: i32) -> bool {
	if fd < 0 {
		return false
	}
	for attempt in 0 ..= 16 {
		acl := rh_acl_get_fd(fd, 0x100) // ACL_TYPE_EXTENDED
		if acl != nil {
			rh_acl_free(acl)
			return false
		}
		err := rh_errno()^
		if err == ENOENT {
			return true
		}
		if err != EINTR || attempt == 16 {
			return false
		}
	}
	return false
}

// F_GETPATH exact spelling: the kernel-reported path of the opened
// object must equal `want` byte for byte. On a case-insensitive
// volume an alias spelling still reports the stored spelling, so a
// case-aliased request path compares unequal and is rejected.
@(private)
getpath_equals :: proc(fd: i32, want: string) -> bool {
	if fd < 0 || len(want) == 0 || len(want) >= 1024 {
		return false
	}
	path: [1024]u8
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 {
		return false // F_GETPATH
	}
	n := 0
	for n < len(path) && path[n] != 0 {
		n += 1
	}
	if n == len(path) || n != len(want) {
		return false
	}
	for i in 0 ..< n {
		if path[i] != want[i] {
			return false
		}
	}
	return true
}

@(private)
getpath_basename_ok :: proc(fd: i32, want_base: string) -> bool {
	if fd < 0 || len(want_base) == 0 || len(want_base) >= 1024 {
		return false
	}
	path: [1024]u8
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(50), &path) != 0 {
		return false
	}
	end := 0
	for end < len(path) && path[end] != 0 {
		end += 1
	}
	if end == len(path) || end == 0 {
		return false
	}
	start := end
	for start > 0 && path[start - 1] != '/' {
		start -= 1
	}
	if start == 0 || end - start != len(want_base) {
		return false
	}
	for i in 0 ..< len(want_base) {
		if path[start + i] != want_base[i] {
			return false
		}
	}
	return true
}

// A pinned directory descriptor is the exact private directory named
// under its parent this instant: same inode/device by name and by fd,
// 0700, effective-UID owned, on the parent device, ACL-free, and with
// the exact kernel basename.
@(private)
dir_binding_ok :: proc(parent: i32, name: string, fd: i32, want_device: u64) -> bool {
	if parent < 0 || fd < 0 || want_device == 0 {
		return false
	}
	dev, ino, _, _, uid, mode, mok := fd_meta(fd)
	if !mok || !dir_meta_ok(mode, uid, dev, want_device) || ino == 0 {
		return false
	}
	if !fd_acl_private(fd) || !getpath_basename_ok(fd, name) {
		return false
	}
	nbuf, ok := name_buffer(name)
	if !ok {
		return false
	}
	ndev, nino, _, _, nuid, nmode, nmok, found := named_meta(parent, cname_of(&nbuf))
	return found && nmok && ndev == dev && nino == ino &&
		dir_meta_ok(nmode, nuid, ndev, want_device)
}

@(private)
host_dir_ok :: proc(root_fd: i32, host_fd: i32, name: string, device: u64) -> bool {
	return dir_binding_ok(root_fd, name, host_fd, device)
}

// A pinned regular-file descriptor is the exact private file named
// under its parent: 0600 single-link, expected device applied to the
// file's own device (never the expected value compared to itself),
// ACL-free, exact kernel basename, name and fd bound to one inode.
@(private)
file_binding_ok :: proc(parent: i32, name: string, fd: i32, want_device: u64) -> bool {
	if parent < 0 || fd < 0 || want_device == 0 {
		return false
	}
	dev, ino, links, _, uid, mode, mok := fd_meta(fd)
	if !mok || !file_meta_ok(mode, links, uid, dev, want_device) || ino == 0 {
		return false
	}
	if !fd_acl_private(fd) || !getpath_basename_ok(fd, name) {
		return false
	}
	nbuf, ok := name_buffer(name)
	if !ok {
		return false
	}
	ndev, nino, nlinks, _, nuid, nmode, nmok, found := named_meta(parent, cname_of(&nbuf))
	return found && nmok && ndev == dev && nino == ino &&
		file_meta_ok(nmode, nlinks, nuid, ndev, want_device)
}

@(private)
file_binding_size_ok :: proc(parent: i32, name: string, fd: i32, device, expected: u64) -> bool {
 if !file_binding_ok(parent, name, fd, device) {return false}
 buf, valid := name_buffer(name)
 if !valid {return false}
 dev, inode, links, size, uid, mode, ok := fd_meta(fd)
 ndev, named_inode, nlinks, named_size, nuid, nmode, named_ok, found := named_meta(parent, cname_of(&buf))
 return ok && named_ok && found && inode == named_inode && dev == ndev && file_meta_ok(mode, links, uid, dev, device) && file_meta_ok(nmode, nlinks, nuid, ndev, device) && fd_acl_private(fd) && size == expected && named_size == expected
}

@(private)
marker_name_ok :: proc(parent: i32, name: string, device: u64) -> bool {
	nbuf, ok := name_buffer(name)
	if !ok || parent < 0 {
		return false
	}
	fd := i32(sys_openat(posix.FD(parent), cname_of(&nbuf), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		return false
	}
	defer posix.close(posix.FD(fd))
	_, _, _, size, _, _, mok := fd_meta(fd)
	return mok && size == 0 && file_binding_ok(parent, name, fd, device)
}

@(private)
name_buffer :: proc(name: string) -> ([128]u8, bool) {
	buf: [128]u8
	if len(name) == 0 || len(name) >= len(buf) {
		return buf, false
	}
	copy(buf[:], name)
	return buf, true
}

@(private)
cname_of :: proc(buf: ^[128]u8) -> cstring {
	return cstring(&buf[0])
}

// Unit tests may trade the device cache flush for a plain fsync, because no test
// can observe a power loss. Every other build always flushes the device.
when ODIN_TEST {
	@(private) FULL_FLUSH :: #config(NOKO_TEST_FULL_FLUSH, true)
} else {
	@(private) FULL_FLUSH :: true
}

@(private)
fullsync :: proc(fd: i32) -> st.Reason {
	result: i32
	when FULL_FLUSH {
		result = posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(Fullsync_Cmd))
	} else {
		result = i32(posix.fsync(posix.FD(fd)))
	}
	if result == 0 {
		return .None
	}
	switch rh_errno()^ {
	case 45, 102, 22:
		return .Unsupported
	case:
		return .IO
	}
}

// fsync(file) + F_FULLFSYNC + fsync(dir) + F_FULLFSYNC(file again), the
// same barrier discipline as the journal publication path.
@(private)
sync_file_and_dir :: proc(fd: i32, dir: i32) -> st.Reason {
	if posix.fsync(posix.FD(fd)) != .OK {
		return .IO
	}
	if r := fullsync(fd); r != .None {
		return r
	}
	if posix.fsync(posix.FD(dir)) != .OK {
		return .IO
	}
	if r := fullsync(fd); r != .None {
		return r
	}
	return .None
}

// Walk ROOT componentwise from / with no-follow directory descriptors.
// Ancestors are trusted; the root itself must be an exact 0700 directory
// owned by the effective UID on the same device chain. Returns a pinned
// descriptor plus the device/inode runstore.acquire expects. The caller
// closes the descriptor exactly once.
@(private)
walk_root :: proc(root: string) -> (fd: i32, device: u64, inode: u64, reason: st.Reason) {
	return walk_root_releasing(root, {})
}

// Check the parent of the opened directory, so a concurrent path replacement
// cannot redirect a pinned instance run or cancellation to the new store.
@(private)
walk_instance_root :: proc(root: string, parent: Instance_Root_Pin) -> (i32, u64, u64, st.Reason) {
	fd, device, inode, reason := walk_root(root)
	if reason != .None || parent == {} {return fd, device, inode, reason}
	info: posix.stat_t
	if posix.fstatat(posix.FD(fd), "..", &info, {.SYMLINK_NOFOLLOW}) == .OK &&
	   u64(u32(info.st_dev)) == parent.device && u64(info.st_ino) == parent.inode {
		return fd, device, inode, .None
	}
	if posix.close(posix.FD(fd)) != .OK {return -1, 0, 0, .IO}
	return -1, 0, 0, .Ownership_Lost
}

@(private)
instance_root_current :: proc(s: ^Session) -> bool {
	path: [1024]u8
	if len(s.req.root) >= len(path) || !getpath_equals(s.root_fd, s.req.root) {return false}
	copy(path[:], s.req.root)
	info: posix.stat_t
	return posix.lstat(cstring(&path[0]), &info) == .OK &&
		u64(u32(info.st_dev)) == s.device && u64(info.st_ino) == s.inode
}

// walk_root with every close of the walk observed by probe.
@(private)
walk_root_releasing :: proc(root: string, probe: st.Release_Probe) -> (fd: i32, device: u64, inode: u64, reason: st.Reason) {
	return walk_root_observed(root, probe, {})
}

@(private)
Directory_Release_Site :: enum {Walk_Parent, Walk_Rejected_Child, Walk_Unwind, Named_Refused}

@(private)
Directory_Release_Observer :: struct {
	ctx: rawptr,
	note: proc(ctx: rawptr, site: Directory_Release_Site, closed: bool) -> bool,
}

@(private)
directory_release :: proc(probe: st.Release_Probe, observer: Directory_Release_Observer, site: Directory_Release_Site, fd: i32) -> bool {
	slot := fd
	ok := release_slot(probe, &slot)
	if observer.note != nil {return observer.note(observer.ctx, site, ok)}
	return ok
}

@(private)
walk_root_observed :: proc(root: string, probe: st.Release_Probe, observer: Directory_Release_Observer) -> (fd: i32, device: u64, inode: u64, reason: st.Reason) {
	if !root_spelling_ok(root) {
		return -1, 0, 0, .Policy
	}
	// Reconstruct the canonical spelling from the components and compare.
	// (root_spelling_ok already rejected empty/dot components and a
	// trailing slash, so the given spelling is canonical.)
	cur := posix.open("/", {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
	if cur < 0 {
		return -1, 0, 0, .IO
	}
	keep := false
	defer if !keep {
		// The observer retains release failure alongside the walk reason.
		_ = directory_release(probe, observer, .Walk_Unwind, i32(cur))
	}
	start := 1
	last := false
	for start < len(root) {
		end := start
		for end < len(root) && root[end] != '/' {
			end += 1
		}
		comp := root[start:end]
		buf: [1024]u8
		if len(comp) >= len(buf) {
			return -1, 0, 0, .Policy
		}
		copy(buf[:], comp)
		next := sys_openat(posix.FD(cur), cstring(&buf[0]), {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK})
		if next < 0 {
			err := rh_errno()^
			if err == ENOENT {
				return -1, 0, 0, .Missing
			}
			if err == ELOOP || err == ENOTDIR {
				return -1, 0, 0, .Policy
			}
			return -1, 0, 0, .IO
		}
		// Exact spelling at every prefix: a case-aliased or otherwise
		// non-canonical component reports a different kernel path.
		if !getpath_equals(i32(next), root[:end]) {
			_ = directory_release(probe, observer, .Walk_Rejected_Child, i32(next))
			return -1, 0, 0, .Policy
		}
		// The child is held before the parent goes, so a failed close of the
		// parent releases the child and returns no directory.
		parent := cur
		cur = next
		if !directory_release(probe, observer, .Walk_Parent, i32(parent)) {
			return -1, 0, 0, .IO
		}
		last = end == len(root)
		start = end + 1
	}
	if root == "/" {
		return -1, 0, 0, .Policy
	}
	_ = last
	dev, ino, _, _, uid, mode, ok := fd_meta(i32(cur))
	if !ok || ino == 0 || mode != 0o040700 || uid != u32(posix.geteuid()) ||
	   !fd_acl_private(i32(cur)) || !getpath_equals(i32(cur), root) {
		return -1, 0, 0, .Policy
	}
	keep = true
	return i32(cur), dev, ino, .None
}

// Open an existing h-IDHEX / IDHEX style directory under root_fd by name.
// The opened descriptor must pass the full private-directory binding:
// 0700, effective UID, parent device, no extended ACL, exact kernel
// basename, and a name->inode binding identical to the descriptor.
@(private)
open_named_dir :: proc(root_fd: i32, name: string) -> (fd: i32, reason: st.Reason) {
	return open_named_dir_observed(root_fd, name, {})
}

@(private)
open_named_dir_observed :: proc(root_fd: i32, name: string, observer: Directory_Release_Observer) -> (fd: i32, reason: st.Reason) {
	nbuf, ok := name_buffer(name)
	cname := cname_of(&nbuf)
	if !ok || root_fd < 0 {
		return -1, .Invalid
	}
	rdev, _, _, _, _, _, rok := fd_meta(root_fd)
	if !rok || rdev == 0 {
		return -1, .Policy
	}
	fd = i32(sys_openat(posix.FD(root_fd), cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		err := rh_errno()^
		if err == ENOENT {
			return -1, .Missing
		}
		if err == ELOOP || err == ENOTDIR {
			return -1, .Policy
		}
		return -1, .IO
	}
	if !dir_binding_ok(root_fd, name, fd, rdev) {
		_ = directory_release({}, observer, .Named_Refused, fd)
		return -1, .Policy
	}
	return fd, .None
}

// Exclusive mkdir 0700 under root_fd, synced. Never removes anything.
@(private)
make_host_dir :: proc(root_fd: i32, name: string) -> (fd: i32, reason: st.Reason) {
	nbuf, ok := name_buffer(name)
	cname := cname_of(&nbuf)
	if !ok || root_fd < 0 {
		return -1, .Invalid
	}
	if posix.mkdirat(posix.FD(root_fd), cname, transmute(posix.mode_t)u16(0o700)) != .OK {
		if rh_errno()^ == EEXIST {
			return -1, .Stale
		}
		return -1, .IO
	}
	synced := posix.fsync(posix.FD(root_fd)) == .OK
	when RUNHOST_DRIVER {
		if st.probe_fault("host_sync") {synced = false}
	}
	if !synced {
		return -1, .IO
	}
	fd = i32(sys_openat(posix.FD(root_fd), cname, {.DIRECTORY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		return -1, .IO
	}
	rdev, _, _, _, _, _, rok := fd_meta(root_fd)
	if !rok || !dir_binding_ok(root_fd, name, fd, rdev) {
		posix.close(posix.FD(fd))
		return -1, .Policy
	}
	return fd, .None
}

@(private)
entry_exists :: proc(dir: i32, name: string) -> (exists: bool, uncertain: bool) {
	nbuf, ok := name_buffer(name)
	cname := cname_of(&nbuf)
	if !ok || dir < 0 {
		return false, true
	}
	_, _, _, _, _, _, mok, found := named_meta(dir, cname)
	if found {
		return true, !mok
	}
	// Distinguish "absent" (ENOENT just observed) from other failures by a
	// fresh no-follow stat result: named_meta reports found=false for both,
	// so re-probe errno through fstatat directly is unnecessary here since
	// callers treat uncertain=true conservatively only on Policy reasons.
	s: posix.stat_t
	if sys_lstatat(posix.FD(dir), cname, &s) == .OK {
		return true, false
	}
	if rh_errno()^ == ENOENT {
		return false, false
	}
	return false, true
}

@(private)
write_all_fd :: proc(fd: i32, data: []u8) -> bool {
	done := 0
	interrupted := 0
	for done < len(data) {
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(int(len(data)) - done))
		if n < 0 {
			if rh_errno()^ != EINTR || interrupted >= 16 {
				return false
			}
			interrupted += 1
			continue
		}
		if n == 0 || int(n) > len(data) - done {
			return false
		}
		done += int(n)
		interrupted = 0
	}
	return true
}

@(private)
read_exact_fd :: proc(fd: i32, dst: []u8) -> (int, bool) {
	when RUNHOST_DRIVER {st.probe_note("read", fd, nil)}
	done := 0
	interrupted := 0
	for done < len(dst) {
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), c.size_t(int(len(dst)) - done))
		if n < 0 {
			if rh_errno()^ != EINTR || interrupted >= 16 {
				return done, false
			}
			interrupted += 1
			continue
		}
		if n == 0 {
			break
		}
		if int(n) > len(dst) - done {
			return done, false
		}
		done += int(n)
		interrupted = 0
	}
	return done, true
}

// Write one immutable host file exclusively and sync it. Any failure leaves
// inert debris; the name is never deleted or reused.
@(private)
write_immutable :: proc(dir: i32, name: string, data: []u8, device: u64) -> st.Reason {
	nbuf, ok := name_buffer(name)
	cname := cname_of(&nbuf)
	if !ok || dir < 0 {
		return .Invalid
	}
	fd := i32(sys_openat(posix.FD(dir), cname, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {
		if rh_errno()^ == EEXIST {
			return .Stale
		}
		return .IO
	}
	keep := false
	defer if !keep {
		posix.close(posix.FD(fd))
	}
	if !file_binding_ok(dir, name, fd, device) {
		return .Policy
	}
	if !write_all_fd(fd, data) {
		return .IO
	}
	when RUNHOST_DRIVER {
		cut_file(true, name)
	}
	if r := sync_file_and_dir(fd, dir); r != .None {
		return r
	}
	when RUNHOST_DRIVER {
		cut_file(false, name)
	}
	// Revalidate after I/O: both snapshots must succeed (a discarded
	// fd_meta error once hid drift), agree on the inode, stay private
	// on the expected device, and report the exact written size.
	_, ino, _, fsize, _, _, fok := fd_meta(fd)
	ndev, nino, nlinks, nsize, nuid, nmode, nmok, found := named_meta(dir, cname)
	if !fok || !found || !nmok || ino == 0 || nino != ino ||
	   !file_meta_ok(nmode, nlinks, nuid, ndev, device) ||
	   fsize != u64(len(data)) || nsize != u64(len(data)) ||
	   !file_binding_ok(dir, name, fd, device) {
		return .Policy
	}
	if posix.close(posix.FD(fd)) != .OK {
		keep = true // descriptor state unknown; do not retry close
		return .IO
	}
	keep = true
	return .None
}

// Read a whole private host file with an exact expected size (0 = any size
// up to max_bytes). Missing and malformed are distinguished by Reason.
@(private)
read_private_file :: proc(
	dir: i32, name: string, dst: []u8, want_size: int, device: u64, checked_close := false,
) -> (n: int, reason: st.Reason) {
	fd: i32
	fd, n, reason = open_private_file(dir, name, dst, want_size, device)
	if !release_slot({}, &fd) && checked_close {return 0, .IO}
	return
}

// The same read, leaving the verified descriptor with the caller, who closes it
// with close_fd. Every refusal returns -1.
@(private)
open_private_file :: proc(
	dir: i32, name: string, dst: []u8, want_size: int, device: u64,
) -> (opened_fd: i32, n: int, reason: st.Reason) {
	opened_fd = -1
	nbuf, ok := name_buffer(name)
	cname := cname_of(&nbuf)
	if !ok || dir < 0 {
		return -1, 0, .Invalid
	}
	fd := i32(sys_openat(posix.FD(dir), cname, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		err := rh_errno()^
		if err == ENOENT {
			return -1, 0, .Missing
		}
		if err == ELOOP || err == ENOTDIR || err == 13 {
			return -1, 0, .Policy
		}
		return -1, 0, .IO
	}
	keep := false
	defer if !keep {posix.close(posix.FD(fd))}
	// The file's own device must equal the expected (root) device;
	// comparing the expectation to itself checked nothing.
	if !file_binding_ok(dir, name, fd, device) {
		return -1, 0, .Policy
	}
	_, ino, _, size, _, _, mok := fd_meta(fd)
	if !mok || ino == 0 {
		return -1, 0, .Policy
	}
	if want_size > 0 && int(size) != want_size {
		return -1, 0, .Bad_Result
	}
	if int(size) > len(dst) {
		return -1, 0, .Bad_Result
	}
	got, rok := read_exact_fd(fd, dst[:size])
	if !rok || got != int(size) {
		return -1, 0, .IO
	}
	// Bounded exact EOF: one more byte must not exist.
	extra: [1]u8
	n2, rok2 := read_exact_fd(fd, extra[:])
	if !rok2 || n2 != 0 {
		return -1, 0, .IO
	}
	// Revalidate after I/O: descriptor and name must still bind the
	// same private inode at the same size.
	_, ino2, _, size2, _, _, mok2 := fd_meta(fd)
	_, nino2, _, nsize2, _, _, nmok2, nfound2 := named_meta(dir, cname)
	if !mok2 || !nfound2 || !nmok2 || ino2 != ino || nino2 != ino ||
	   size2 != size || nsize2 != size || !file_binding_ok(dir, name, fd, device) {
		return -1, 0, .Policy
	}
	keep = true
	return fd, int(size), .None
}

// A descriptor from open_private_file read once more into dst, which has the
// size it then had: still the named private file and still those bytes.
@(private)
private_file_unchanged :: proc(dir: i32, name: string, fd: i32, device: u64, dst: []u8, digest: [32]u8) -> bool {
	if !file_binding_size_ok(dir, name, fd, device, u64(len(dst))) {return false}
	if posix.lseek(posix.FD(fd), 0, .SET) != 0 {return false}
	got, read_ok := read_exact_fd(fd, dst)
	if !read_ok || got != len(dst) || sha256(dst) != digest {return false}
	extra: [1]u8
	more, more_ok := read_exact_fd(fd, extra[:])
	return more_ok && more == 0 && file_binding_size_ok(dir, name, fd, device, u64(len(dst)))
}

@(private)
close_fd :: proc(fd: i32) {
	if fd >= 0 {
		posix.close(posix.FD(fd))
	}
}
