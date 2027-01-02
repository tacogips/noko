#+build darwin
package knowledgestore

// Private Darwin storage for one knowledge directory. The caller supplies an
// already opened private directory descriptor; this package never resolves a
// global path, reads the environment or touches any other directory. Reads
// create nothing. Writers hold an exclusive flock on the directory, reload the
// image, run the pure domain, prepare the complete candidate image and
// publish it through an exclusive same-directory stage and an atomic rename.
// Attachment objects are content addressed under objects/ and installed
// exclusively before any image references them.

import kn ".."
import "core:c"
import "core:mem"
import "core:sync"
import "core:sys/posix"
import darwinfs "../../darwinfs"

foreign import kn_libc "system:c"

@(default_calling_convention = "c")
foreign kn_libc {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	sys_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	sys_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	sys_flock :: proc(fd: i32, op: i32) -> i32 ---
}

IMAGE_NAME :: "knowledge.img"
STAGE_PREFIX :: "knowledge.stage."
OBJECTS_NAME :: "objects"
OBJECT_STAGE :: "stage."
// Fault boundaries are numbered across one write: an attachment of a new
// object has six object boundaries first (objects directory ready, stage
// created, written, synced, installed, directory synced), then the seven image
// boundaries (stage created, written, synced, before rename: the old image
// stays; after rename, after directory sync, after final sync:
// Indeterminate). Writes without a new object start at the image boundaries.
CUT_POINTS :: 13

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
EEXIST :: 17
@(private)
EWOULDBLOCK :: 35
@(private)
EINTR_RETRIES :: 16
@(private)
MAX_STAGE_ATTEMPTS :: 16

// Darwin syscall constants for the private directory and durable image.
@(private) ENOTSUP :: 45
@(private) EOPNOTSUPP :: 102
@(private) EINVAL :: 22
@(private) ELOOP :: 62
@(private) F_FULLFSYNC :: 51
@(private) ACL_TYPE_EXTENDED :: 0x100
@(private) LOCK_EX :: 2
@(private) LOCK_NB :: 4
@(private) LOCK_UN :: 8

// Write steps that a test can act on or fail.
@(private)
Object_Step :: enum u8 {
	Image_Staged, // the image stage is synced, its check and the rename come next
	Before_Install, // the stage is synced, its check and the exclusive rename come next
	Installed, // renamed to the digest, the installed file is not yet checked
	Sync_Objects, // the objects directory is about to be synced
}

@(private)
Object_Probe :: struct {
	data: rawptr, // lifetime: owned by whoever installs the probe, which outlives the store handle
	// False makes the step fail; an installed object cannot fail this way.
	call: proc(data: rawptr, step: Object_Step, objfd: i32) -> bool,
}

Store :: struct {
	probe:        Object_Probe, // test control, zero in production
	allocator:    mem.Allocator,
	dir:          i32,
	device:       u64,
	// Test control: fail at the nth boundary of the next write (zero disables).
	cut:          int,
	needs_reload: bool,
	steps:        int,
	stage_seq:    u64,
}

@(private)
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
to_meta :: proc(st: posix.stat_t) -> Meta {
	return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}
}

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	for attempt in 0 ..= EINTR_RETRIES {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK {
			if st.st_size < 0 {return {}, false}
			return to_meta(st), true
		}
		if sys_errno()^ != EINTR || attempt == EINTR_RETRIES {return {}, false}
	}
	return {}, false
}

@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, ok: bool) {
	for attempt in 0 ..= EINTR_RETRIES {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
			if st.st_size < 0 {return {}, true, false}
			return to_meta(st), true, true
		}
		err := sys_errno()^
		if err == ENOENT {return {}, false, true}
		if err != EINTR || attempt == EINTR_RETRIES {return {}, false, false}
	}
	return {}, false, false
}

// No granting ACL on the descriptor. ENOENT is the only proof of absence.
@(private)
acl_private :: proc(fd: i32) -> bool {
	for attempt in 0 ..= EINTR_RETRIES {
		acl := sys_acl_get(fd, ACL_TYPE_EXTENDED)
		if acl != nil {
			sys_acl_free(acl)
			return false
		}
		err := sys_errno()^
		if err == ENOENT {return true}
		if err != EINTR || attempt == EINTR_RETRIES {return false}
	}
	return false
}

@(private)
dir_ok :: proc(m: Meta) -> bool {
	return m.mode == 0o040700 && m.uid == u32(posix.geteuid()) && m.device != 0 && m.inode != 0
}

@(private)
private_regular :: proc(m: Meta, device: u64, uid: u32) -> bool {
	return m.mode == 0o100600 && m.uid == uid && m.device == device && m.inode != 0
}

@(private)
file_ok :: proc(m: Meta, device: u64) -> bool {
	return private_regular(m, device, u32(posix.geteuid())) && m.links == 1
}

// Open an independent handle on a private 0700 directory the caller owns.
// The caller's descriptor stays the caller's and is never closed here.
open :: proc(dir_fd: i32, allocator := context.allocator) -> (s: ^Store, why: kn.Reason) {
	if dir_fd < 0 {return nil, .Invalid}
	given, gok := fd_meta(dir_fd)
	if !gok {return nil, .Invalid}
	if !dir_ok(given) || !acl_private(dir_fd) {return nil, .Unsafe_Path}
	own := i32(posix.openat(posix.FD(dir_fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if own < 0 {return nil, .IO}
	m, mok := fd_meta(own)
	if !mok || !dir_ok(m) || m.device != given.device || m.inode != given.inode || !acl_private(own) {
		posix.close(posix.FD(own))
		return nil, .Unsafe_Path
	}
	st, err := new(Store, allocator)
	if err != .None {
		posix.close(posix.FD(own))
		return nil, .Out_Of_Memory
	}
	st^ = Store{allocator = allocator, dir = own, device = m.device}
	return st, .None
}

close :: proc(s: ^Store) {
	_ = close_checked(s)
}

// Releases the handle even if the system reports a close error.
close_checked :: proc(s: ^Store) -> bool {
	if s == nil {return true}
	closed := posix.close(posix.FD(s.dir)) == .OK
	allocator := s.allocator
	free(s, allocator)
	return closed
}

@(private)
read_all :: proc(fd: i32, dst: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(dst) {
		remaining: int = len(dst) - done
		n := posix.read(posix.FD(fd), raw_data(dst[done:]), c.size_t(uint(remaining)))
		if n < 0 {
			if sys_errno()^ != EINTR || interrupted >= EINTR_RETRIES {return false}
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
write_all :: proc(fd: i32, data: []u8) -> bool {
	done, interrupted := 0, 0
	for done < len(data) {
		remaining: int = len(data) - done
		n := posix.write(posix.FD(fd), raw_data(data[done:]), c.size_t(uint(remaining)))
		if n < 0 {
			if sys_errno()^ != EINTR || interrupted >= EINTR_RETRIES {return false}
			interrupted += 1
			continue
		}
		if n == 0 || int(n) > remaining {return false}
		done += int(n)
		interrupted = 0
	}
	return true
}

@(private)
fullsync :: proc(fd: i32) -> kn.Reason {
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_FULLFSYNC)) == 0 {return .None}
	switch sys_errno()^ {
	case ENOTSUP, EOPNOTSUPP, EINVAL: return .Unsupported
	case: return .IO
	}
}

@(private)
cut_here :: proc(s: ^Store) -> bool {
	s.steps += 1
	return s.cut != 0 && s.steps == s.cut
}

// A legitimate writer renames a new private image over the old one under its
// exclusive lock. That is proven only when the held descriptor is still a
// private regular file of this store (linked once, or already unlinked) and the
// name now holds a different, fully valid private file. Anything else stays
// unsafe. The held bytes are never accepted in either case.
@(private)
replaced :: proc(prev_inode: u64, held: Meta, now: Meta, now_found: bool, device: u64, uid: u32) -> bool {
	held_ok := private_regular(held, device, uid) && held.links <= 1
	now_ok := now_found && private_regular(now, device, uid) && now.links == 1
	return held_ok && now_ok && now.inode != prev_inode
}

// Load the current complete image. A missing file is the empty version zero
// store and nothing is created.
@(private)
load :: proc(s: ^Store, a: mem.Allocator) -> (state: kn.State, why: kn.Reason) {
	before, found, ok := named_meta(s.dir, IMAGE_NAME)
	if !ok {return {}, .IO}
	if !found {return kn.state_init(a), .None}
	if !file_ok(before, s.device) {return {}, .Unsafe_Path}
	if before.size > kn.MAX_IMAGE {return {}, .Corrupt}
	fd := i32(posix.openat(posix.FD(s.dir), IMAGE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		if sys_errno()^ == ELOOP {return {}, .Unsafe_Path}
		return {}, .IO
	}
	defer posix.close(posix.FD(fd))
	opened, mok := fd_meta(fd)
	if !mok {return {}, .Unsafe_Path}
	// A rename between the lookup and the open may leave the same inode
	// unlinked (zero links) with unchanged size; that is a replacement too.
	if opened.inode != before.inode || (opened.links == 0 && opened.size == before.size) {
		cur, cfound, cok := named_meta(s.dir, IMAGE_NAME)
		if cok && acl_private(fd) && replaced(before.inode, opened, cur, cfound, s.device, u32(posix.geteuid())) {return {}, .Busy}
		return {}, .Unsafe_Path
	}
	if !file_ok(opened, s.device) || opened.size != before.size || !acl_private(fd) {
		return {}, .Unsafe_Path
	}
	buf, err := make([]u8, int(before.size), a)
	if err != .None {return {}, .Out_Of_Memory}
	defer delete(buf, a)
	if !read_all(fd, buf) {return {}, .IO}
	after, aok := fd_meta(fd)
	named, nfound, nok := named_meta(s.dir, IMAGE_NAME)
	if aok && nok && after.size == before.size && after.inode == opened.inode && after.device == opened.device &&
	   replaced(opened.inode, after, named, nfound, s.device, u32(posix.geteuid())) {
		return {}, .Busy
	}
	if !aok || !nok || !nfound || after.size != before.size || named.inode != opened.inode || named.device != opened.device || !file_ok(named, s.device) {
		return {}, .Unsafe_Path
	}
	return decode(buf, a)
}

// Reload the committed image as a caller-owned state; release it with
// kn.state_release. Clears a pending Indeterminate result because the caller
// now sees the durable image.
snapshot :: proc(s: ^Store, allocator := context.allocator) -> (state: kn.State, why: kn.Reason) {
	state, why = load(s, allocator)
	if why == .None {s.needs_reload = false}
	return
}

@(private)
num_name :: proc(buf: ^[128]u8, prefix: string, x, y: u64) -> cstring {
	n := copy(buf[:], prefix)
	put :: proc(out: ^[128]u8, at: ^int, v: u64) {
		digits: [20]u8
		k := 0
		d := v
		for {
			digits[k] = u8('0' + d % 10)
			k += 1
			d /= 10
			if d == 0 {break}
		}
		for k > 0 {
			k -= 1
			out[at^] = digits[k]
			at^ += 1
		}
	}
	put(buf, &n, x)
	buf[n] = '.'
	n += 1
	put(buf, &n, y)
	buf[n] = 0
	return cstring(&buf[0])
}

// Image stage names are never restarted by a new handle: a stage that a dead
// process left behind does not occupy a name of this one.
@(private)
image_ticket: u32

// Publish a fully encoded image. Failure before the rename leaves the old
// image; failure after it is Indeterminate and requires a reload.
@(private)
publish :: proc(s: ^Store, image: []u8, version: u64) -> kn.Reason {
	name_buf: [128]u8
	fd: i32 = -1
	name: cstring
	for _ in 0 ..< MAX_STAGE_ATTEMPTS {
		ticket := u64(posix.getpid()) << 32 | u64(sync.atomic_add(&image_ticket, 1) + 1)
		name = num_name(&name_buf, STAGE_PREFIX, version, ticket)
		fd = i32(posix.openat(posix.FD(s.dir), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {break}
		if sys_errno()^ != EEXIST {return .IO}
	}
	if fd < 0 {return .Busy}
	defer posix.close(posix.FD(fd))
	// Without the identity of the stage its name is never touched again. Every
	// later failure before the rename removes the stage it can prove is its own.
	staged, mok := fd_meta(fd)
	if !mok {return .Unsafe_Path}
	if !file_ok(staged, s.device) || !acl_private(fd) {return abandon_stage(s.dir, name, staged, s.device, .Unsafe_Path)}
	if cut_here(s) {return abandon_stage(s.dir, name, staged, s.device, .IO)}
	if !write_all(fd, image) {return abandon_stage(s.dir, name, staged, s.device, .IO)}
	if cut_here(s) {return abandon_stage(s.dir, name, staged, s.device, .IO)}
	if posix.fsync(posix.FD(fd)) != .OK {return abandon_stage(s.dir, name, staged, s.device, .IO)}
	if r := fullsync(fd); r != .None {return abandon_stage(s.dir, name, staged, s.device, r)}
	if cut_here(s) {return abandon_stage(s.dir, name, staged, s.device, .IO)}
	if !probed(s, .Image_Staged, s.dir) {return abandon_stage(s.dir, name, staged, s.device, .IO)}
	if r := stage_holds(s, s.dir, name, staged, image); r != .None {return abandon_stage(s.dir, name, staged, s.device, r)}
	if cut_here(s) {return abandon_stage(s.dir, name, staged, s.device, .IO)}
	if posix.renameat(posix.FD(s.dir), name, posix.FD(s.dir), IMAGE_NAME) != .OK {return abandon_stage(s.dir, name, staged, s.device, .IO)}
	s.needs_reload = true
	if cut_here(s) {return .Indeterminate}
	if posix.fsync(posix.FD(s.dir)) != .OK {return .Indeterminate}
	if cut_here(s) {return .Indeterminate}
	if fullsync(fd) != .None {return .Indeterminate}
	if cut_here(s) {return .Indeterminate}
	final, fok, fnok := named_meta(s.dir, IMAGE_NAME)
	if !fnok || !fok || final.inode != staged.inode || final.size != u64(len(image)) || !file_ok(final, s.device) {return .Indeterminate}
	s.needs_reload = false
	return .None
}

// ---- Attachment objects -------------------------------------------------

@(private)
object_name :: proc(buf: ^[65]u8, digest: kn.Content_ID) -> cstring {
	hex := kn.content_hex(digest)
	copy(buf[:64], hex[:])
	buf[64] = 0
	return cstring(&buf[0])
}

// The private objects directory. Only a writer creates it.
@(private)
open_objects :: proc(s: ^Store, create: bool) -> (fd: i32, why: kn.Reason) {
	m, found, ok := named_meta(s.dir, OBJECTS_NAME)
	if !ok {return -1, .IO}
	if !found {
		if !create {return -1, .Object_Missing}
		if posix.mkdirat(posix.FD(s.dir), OBJECTS_NAME, transmute(posix.mode_t)u16(0o700)) != .OK && sys_errno()^ != EEXIST {return -1, .IO}
		if posix.fsync(posix.FD(s.dir)) != .OK {return -1, .IO}
		m, found, ok = named_meta(s.dir, OBJECTS_NAME)
		if !ok || !found {return -1, .IO}
	}
	if !dir_ok(m) || m.device != s.device {return -1, .Unsafe_Path}
	fd = i32(posix.openat(posix.FD(s.dir), OBJECTS_NAME, {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if fd < 0 {return -1, .Unsafe_Path}
	opened, mok := fd_meta(fd)
	if !mok || !dir_ok(opened) || opened.inode != m.inode || opened.device != m.device || !acl_private(fd) {
		posix.close(posix.FD(fd))
		return -1, .Unsafe_Path
	}
	return fd, .None
}

// Open the object file for exactly this digest and length. A missing name,
// wrong size or unsafe file is refused without touching it.
@(private)
object_open :: proc(s: ^Store, objfd: i32, digest: kn.Content_ID, length: u64) -> (fd: i32, why: kn.Reason) {
	buf: [65]u8
	name := object_name(&buf, digest)
	m, found, ok := named_meta(objfd, name)
	if !ok {return -1, .IO}
	if !found {return -1, .Object_Missing}
	if !file_ok(m, s.device) {return -1, .Unsafe_Path}
	if m.size != length || length > kn.MAX_ATTACHMENT {return -1, .Object_Corrupt}
	fd = i32(posix.openat(posix.FD(objfd), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return -1, .Unsafe_Path}
	opened, mok := fd_meta(fd)
	if !mok || !file_ok(opened, s.device) || opened.inode != m.inode || opened.size != m.size || !acl_private(fd) {
		posix.close(posix.FD(fd))
		return -1, .Unsafe_Path
	}
	return fd, .None
}

// Read an object completely and verify it matches its content ID. verified is
// the identity of the file whose bytes were checked.
@(private)
object_read :: proc(s: ^Store, objfd: i32, digest: kn.Content_ID, length: u64, a: mem.Allocator) -> (data: []u8, verified: Meta, why: kn.Reason) {
	fd, orc := object_open(s, objfd, digest, length)
	if orc != .None {return nil, {}, orc}
	defer posix.close(posix.FD(fd))
	opened, mok := fd_meta(fd)
	if !mok {return nil, {}, .Unsafe_Path}
	buf, err := make([]u8, int(length), a)
	if err != .None {return nil, {}, .Out_Of_Memory}
	if !read_all(fd, buf) {
		delete(buf, a)
		return nil, {}, .Object_Corrupt
	}
	if kn.content_id_of(buf) != digest {
		delete(buf, a)
		return nil, {}, .Object_Corrupt
	}
	return buf, opened, .None
}

@(private)
object_verify :: proc(s: ^Store, objfd: i32, digest: kn.Content_ID, length: u64, a: mem.Allocator) -> (verified: Meta, why: kn.Reason) {
	data, m, rc := object_read(s, objfd, digest, length, a)
	if rc != .None {return {}, rc}
	delete(data, a)
	return m, .None
}

@(private)
probed :: proc(s: ^Store, step: Object_Step, objfd: i32) -> bool {
	return s.probe.call == nil || s.probe.call(s.probe.data, step, objfd)
}

// Sync the objects directory, then require that the store still reaches the
// verified file under the digest through it: neither may have been replaced.
@(private)
sync_objects :: proc(s: ^Store, objfd: i32, digest: kn.Content_ID, verified: Meta) -> kn.Reason {
	if !probed(s, .Sync_Objects, objfd) || posix.fsync(posix.FD(objfd)) != .OK {return .IO}
	held, hok := fd_meta(objfd)
	dir, dfound, dok := named_meta(s.dir, OBJECTS_NAME)
	if !hok || !dok || !dfound || !dir_ok(dir) || dir.inode != held.inode || dir.device != held.device {return .Unsafe_Path}
	buf: [65]u8
	now, same := names_staged(objfd, object_name(&buf, digest), verified)
	if !same || !file_ok(now, s.device) || now.size != verified.size {return .Unsafe_Path}
	return .None
}

// An object already under the digest must match exactly. Whoever installed it
// may have stopped before the directory sync, so sync before it is referenced.
@(private)
confirm_reused :: proc(s: ^Store, objfd: i32, digest: kn.Content_ID, length: u64, a: mem.Allocator) -> kn.Reason {
	verified, r := object_verify(s, objfd, digest, length, a)
	if r == .Object_Corrupt {return .Object_Conflict}
	if r != .None {return r}
	return sync_objects(s, objfd, digest, verified)
}

// Does name in dir still hold the file that was staged? A check covers
// substitutions visible when it runs.
@(private)
names_staged :: proc(dir: i32, name: cstring, staged: Meta) -> (now: Meta, same: bool) {
	m, found, ok := named_meta(dir, name)
	return m, ok && found && m.inode == staged.inode && m.device == staged.device
}

// Bytes compared per read of a stage before it is renamed.
@(private)
COMPARE_CHUNK :: 64 * 1024

// Whether name in dir is still the staged file, private and holding exactly
// data. The image and every object stage pass this just before their rename,
// which the check does not make atomic with it.
@(private)
stage_holds :: proc(s: ^Store, dir: i32, name: cstring, staged: Meta, data: []u8) -> kn.Reason {
	named, same := names_staged(dir, name, staged)
	if !same || !file_ok(named, s.device) || named.size != u64(len(data)) {return .Unsafe_Path}
	fd := i32(posix.openat(posix.FD(dir), name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Unsafe_Path}
	result := fd_holds(s, fd, staged, data)
	if posix.close(posix.FD(fd)) != .OK && result == .None {result = .IO}
	return result
}

@(private)
fd_holds :: proc(s: ^Store, fd: i32, staged: Meta, data: []u8) -> kn.Reason {
	opened, ok := fd_meta(fd)
	if !ok || !file_ok(opened, s.device) || opened.inode != staged.inode || opened.size != u64(len(data)) || !acl_private(fd) {
		return .Unsafe_Path
	}
	chunk: [COMPARE_CHUNK]u8
	for done := 0; done < len(data); {
		n := min(len(chunk), len(data) - done)
		if !read_all(fd, chunk[:n]) {return .IO}
		if mem.compare(chunk[:n], data[done:done + n]) != 0 {return .Unsafe_Path}
		done += n
	}
	// Appended bytes would not be seen by the reads above.
	after, aok := fd_meta(fd)
	if !aok || after.size != u64(len(data)) {return .Unsafe_Path}
	return .None
}

// Remove a failed stage. Only a name that still holds the staged file as a
// private single link is removed: another file there, or a second link to the
// staged one, is left alone.
@(private)
abandon_stage :: proc(dir: i32, name: cstring, staged: Meta, device: u64, reason: kn.Reason) -> kn.Reason {
	if now, same := names_staged(dir, name, staged); same && file_ok(now, device) {
		posix.unlinkat(posix.FD(dir), name, {})
	}
	return reason
}

// Install bytes under their digest. An existing object must match exactly and
// is reused; anything else under that name is a conflict that is never
// overwritten. New objects are staged, synced and installed without
// replacement before the caller references them.
@(private)
object_install :: proc(s: ^Store, digest: kn.Content_ID, data: []u8, a: mem.Allocator) -> kn.Reason {
	objfd, orc := open_objects(s, true)
	if orc != .None {return orc}
	defer posix.close(posix.FD(objfd))
	if cut_here(s) {return .IO}
	buf: [65]u8
	final := object_name(&buf, digest)
	_, found, mok := named_meta(objfd, final)
	if !mok {return .IO}
	if found {return confirm_reused(s, objfd, digest, u64(len(data)), a)}
	name_buf: [128]u8
	fd: i32 = -1
	stage: cstring
	for _ in 0 ..< MAX_STAGE_ATTEMPTS {
		s.stage_seq += 1
		stage = num_name(&name_buf, OBJECT_STAGE, u64(posix.getpid()), s.stage_seq)
		fd = i32(posix.openat(posix.FD(objfd), stage, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {break}
		if sys_errno()^ != EEXIST {return .IO}
	}
	if fd < 0 {return .Busy}
	defer posix.close(posix.FD(fd))
	// Without the identity of the stage its name is never touched again.
	staged, sok := fd_meta(fd)
	if !sok {return .IO}
	if !file_ok(staged, s.device) || !acl_private(fd) {return abandon_stage(objfd, stage, staged, s.device, .Unsafe_Path)}
	if cut_here(s) {return abandon_stage(objfd, stage, staged, s.device, .IO)}
	if !write_all(fd, data) {return abandon_stage(objfd, stage, staged, s.device, .IO)}
	if cut_here(s) {return abandon_stage(objfd, stage, staged, s.device, .IO)}
	if posix.fsync(posix.FD(fd)) != .OK {return abandon_stage(objfd, stage, staged, s.device, .IO)}
	if r := fullsync(fd); r != .None {return abandon_stage(objfd, stage, staged, s.device, r)}
	if cut_here(s) {return abandon_stage(objfd, stage, staged, s.device, .IO)}
	if !probed(s, .Before_Install, objfd) {return abandon_stage(objfd, stage, staged, s.device, .IO)}
	// The digest was computed from data, so only the file that received data,
	// still holding it, may take its name.
	if r := stage_holds(s, objfd, stage, staged, data); r != .None {return abandon_stage(objfd, stage, staged, s.device, r)}
	if !darwinfs.rename_exclusive(objfd, stage, objfd, final) {
		if sys_errno()^ == EEXIST {
			// Another writer installed it first: it must match exactly.
			abandon_stage(objfd, stage, staged, s.device, .None)
			return confirm_reused(s, objfd, digest, u64(len(data)), a)
		}
		return abandon_stage(objfd, stage, staged, s.device, .IO)
	}
	probed(s, .Installed, objfd)
	// Nothing binds the digest unless the staged file is what took its name. A
	// file that did is left where it is.
	installed, same := names_staged(objfd, final, staged)
	if !same || !file_ok(installed, s.device) || installed.size != u64(len(data)) {return .Unsafe_Path}
	if cut_here(s) {return .IO}
	if r := sync_objects(s, objfd, digest, installed); r != .None {return r}
	if cut_here(s) {return .IO}
	return .None
}

// ---- Writes ---------------------------------------------------------------

@(private)
lock :: proc(s: ^Store) -> kn.Reason {
	if s.needs_reload {return .Indeterminate}
	if sys_flock(s.dir, LOCK_EX | LOCK_NB) != 0 {
		if sys_errno()^ == EWOULDBLOCK {return .Busy}
		return .IO
	}
	s.steps = 0
	return .None
}

@(private)
unlock :: proc(s: ^Store) {
	sys_flock(s.dir, LOCK_UN)
}

// Encode the candidate and publish it. Anything but success returns the zero
// receipt: a failed or uncertain publication never reports a result.
@(private)
commit :: proc(s: ^Store, state: ^kn.State, r: kn.Result, a: mem.Allocator) -> kn.Result {
	image, ierr := encode(state, a)
	if ierr != .None {return kn.Result{reason = ierr}}
	defer delete(image, a)
	if pr := publish(s, image, state.version); pr != .None {return kn.Result{reason = pr}}
	return r
}

// Apply one regular command under the directory writer lock. A stale expected
// version is detected on the freshly loaded image, before any edit. Attach
// has its own entry point because it carries bytes.
apply :: proc(s: ^Store, expected_version: u64, grant: kn.Grant, cmd: kn.Command, allocator := context.allocator) -> kn.Result {
	if _, is_attach := cmd.(kn.Attach); is_attach {return kn.Result{reason = .Invalid}}
	if r := lock(s); r != .None {return kn.Result{reason = r}}
	defer unlock(s)
	state, why := load(s, allocator)
	if why != .None {return kn.Result{reason = why}}
	defer kn.state_release(&state)
	r := kn.apply(&state, expected_version, grant, cmd)
	if r.reason != .None || !r.changed {return r}
	return commit(s, &state, r, allocator)
}

// Trusted System ingest of immutable material.
ingest :: proc(s: ^Store, expected_version: u64, sys: kn.System_Grant, ing: kn.Ingest, allocator := context.allocator) -> kn.Result {
	if r := lock(s); r != .None {return kn.Result{reason = r}}
	defer unlock(s)
	state, why := load(s, allocator)
	if why != .None {return kn.Result{reason = why}}
	defer kn.state_release(&state)
	r := kn.apply_ingest(&state, expected_version, sys, ing)
	if r.reason != .None || !r.changed {return r}
	return commit(s, &state, r, allocator)
}

// Attach actual bytes to the checked note revision. The domain decides first,
// so a rejected call stores nothing. The object is installed and synced
// before the image that references it is published.
attach :: proc(s: ^Store, expected_version: u64, grant: kn.Grant, id: kn.Note_ID, expected_revision: u64, media_type: string, data: []u8, allocator := context.allocator) -> kn.Result {
	if len(data) > kn.MAX_ATTACHMENT {return kn.Result{reason = .Too_Large}}
	if r := lock(s); r != .None {return kn.Result{reason = r}}
	defer unlock(s)
	state, why := load(s, allocator)
	if why != .None {return kn.Result{reason = why}}
	defer kn.state_release(&state)
	digest := kn.content_id_of(data)
	r := kn.apply(&state, expected_version, grant, kn.Attach{id, expected_revision, digest, u64(len(data)), media_type})
	if r.reason != .None {return r}
	when kn.MUTANT == "early_publish" {
		// Seeded defect: reference the object before it is installed.
		if r.changed {
			if res := commit(s, &state, r, allocator); res.reason != .None {return res}
		}
		if orc := object_install(s, digest, data, allocator); orc != .None {return kn.Result{reason = orc}}
		return r
	} else {
		if orc := object_install(s, digest, data, allocator); orc != .None {return kn.Result{reason = orc}}
		if !r.changed {return r}
		return commit(s, &state, r, allocator)
	}
}

// ---- Reads ----------------------------------------------------------------

// Every referenced object must exist with the right length and digest before
// the note is exposed.
@(private)
verify_note :: proc(s: ^Store, state: ^kn.State, id: kn.Note_ID, a: mem.Allocator) -> kn.Reason {
	first, _ := kn.binding_slot(state, id, kn.Content_ID{})
	if first >= len(state.bindings) || state.bindings[first].note != id {return .None}
	objfd, why := open_objects(s, false)
	if why != .None {return why}
	defer posix.close(posix.FD(objfd))
	for k := first; k < len(state.bindings) && state.bindings[k].note == id; k += 1 {
		b := state.bindings[k]
		if _, r := object_verify(s, objfd, b.digest, b.length, a); r != .None {return r}
	}
	return .None
}

list :: proc(s: ^Store, grant: kn.Grant, f: kn.Filter, after: kn.Note_ID, limit: int, allocator := context.allocator) -> (p: kn.Page, why: kn.Reason) {
	state, lrc := load(s, allocator)
	if lrc != .None {return {}, lrc}
	defer kn.state_release(&state)
	p, why = kn.list(&state, grant, f, after, limit, allocator)
	if why != .None {return {}, why}
	for row in p.rows {
		if r := verify_note(s, &state, row.id, allocator); r != .None {
			kn.page_release(&p, allocator)
			return {}, r
		}
	}
	return p, .None
}

detail :: proc(s: ^Store, grant: kn.Grant, id: kn.Note_ID, allocator := context.allocator) -> (m: kn.Summary, why: kn.Reason) {
	state, lrc := load(s, allocator)
	if lrc != .None {return {}, lrc}
	defer kn.state_release(&state)
	m, why = kn.detail(&state, grant, id, allocator)
	if why != .None {return {}, why}
	if r := verify_note(s, &state, id, allocator); r != .None {
		kn.summary_release(&m, allocator)
		return {}, r
	}
	return m, .None
}

outgoing :: proc(s: ^Store, grant: kn.Grant, id: kn.Note_ID, allocator := context.allocator) -> (rows: []kn.Edge_Row, why: kn.Reason) {
	state, lrc := load(s, allocator)
	if lrc != .None {return nil, lrc}
	defer kn.state_release(&state)
	return kn.outgoing(&state, grant, id, allocator)
}

// Explicit Markdown retrieval for a live note at its current revision.
read_markdown :: proc(s: ^Store, grant: kn.Grant, id: kn.Note_ID, revision: u64, allocator := context.allocator) -> (text: string, why: kn.Reason) {
	state, lrc := load(s, allocator)
	if lrc != .None {return "", lrc}
	defer kn.state_release(&state)
	text, why = kn.read_markdown(&state, grant, id, revision, allocator)
	if why != .None {return "", why}
	if r := verify_note(s, &state, id, allocator); r != .None {
		kn.drop(text, allocator)
		return "", r
	}
	return text, .None
}

Attachment :: struct {
	bytes: []u8,
	media: string,
}

attachment_release :: proc(x: ^Attachment, a: mem.Allocator) {
	if len(x.bytes) > 0 {delete(x.bytes, a)}
	kn.drop(x.media, a)
	x^ = {}
}

// Explicit attachment retrieval. The binding for this note revision decides;
// bytes are returned only after length and digest verification.
read_attachment :: proc(s: ^Store, grant: kn.Grant, id: kn.Note_ID, revision: u64, digest: kn.Content_ID, allocator := context.allocator) -> (out: Attachment, why: kn.Reason) {
	state, lrc := load(s, allocator)
	if lrc != .None {return {}, lrc}
	defer kn.state_release(&state)
	row, brc := kn.binding_of(&state, grant, id, revision, digest, allocator)
	if brc != .None {return {}, brc}
	objfd, orc := open_objects(s, false)
	if orc != .None {
		kn.binding_row_release(&row, allocator)
		return {}, orc
	}
	defer posix.close(posix.FD(objfd))
	data, _, drc := object_read(s, objfd, digest, row.length, allocator)
	if drc != .None {
		kn.binding_row_release(&row, allocator)
		return {}, drc
	}
	return Attachment{data, row.media}, .None
}

find_by_title :: proc(s: ^Store, grant: kn.Grant, library, notebook: string, topic: kn.Topic_Filter, title: string, allocator := context.allocator) -> (id: kn.Note_ID, why: kn.Reason) {
	state, lrc := load(s, allocator)
	if lrc != .None {return 0, lrc}
	defer kn.state_release(&state)
	return kn.find_by_title(&state, grant, library, notebook, topic, title, allocator)
}

changes_since :: proc(s: ^Store, grant: kn.Grant, cursor: kn.Cursor, limit: int, allocator := context.allocator) -> (p: kn.Change_Page, why: kn.Reason) {
	state, lrc := load(s, allocator)
	if lrc != .None {return {}, lrc}
	defer kn.state_release(&state)
	return kn.changes_since(&state, grant, cursor, limit, allocator)
}

tombstone :: proc(s: ^Store, grant: kn.Grant, id: kn.Note_ID, allocator := context.allocator) -> (t: kn.Tombstone, why: kn.Reason) {
	state, lrc := load(s, allocator)
	if lrc != .None {return {}, lrc}
	defer kn.state_release(&state)
	return kn.tombstone_of(&state, grant, id, allocator)
}

// Verify every attachment object of one note against an already loaded state
// (existence, length and digest) without reloading the image. Intended for a
// caller that holds a snapshot from this store and exposes only note text.
verify :: proc(s: ^Store, state: ^kn.State, id: kn.Note_ID, allocator := context.allocator) -> kn.Reason {
	return verify_note(s, state, id, allocator)
}
