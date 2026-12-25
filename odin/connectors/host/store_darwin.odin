#+build darwin
package connector_host

// Dedicated private store. One 0700 directory per owner holds one 0600 snapshot,
// connectors.store. The directory lock is exclusive with bounded contention and is held
// for the whole operation, so lifecycle changes and invocations serialize. Publication
// stages in the same directory, writes fully, syncs, verifies the candidate, rechecks
// the directory, the stage and the expected head, renames atomically and syncs the
// directory. Any outcome after the rename that cannot be confirmed is ambiguous and
// never retried. Missing, unsafe or corrupt files are never repaired. Only an explicit
// create bootstraps.

import "core:crypto"
import "core:math/rand"
import "core:sync"
import "core:sys/posix"

STORE_FILE :: "connectors.store"

// Fault injection exists only in builds that define HOST_FAULTS.
FAULTS :: #config(HOST_FAULTS, false)

Fault :: enum u8 {
	None,
	Create, // staging create
	Write, // short write of the stage
	File_Sync,
	Rename, // fails before the rename
	Rename_Ack, // the rename happened but reports failure
	Dir_Sync, // after the rename
	Readback, // acknowledgement readback fails
	Stale_Errno, // errno holds an earlier failure when the directory is listed
	List_Directory, // the listing fails after the dot entries
}

when FAULTS {
	@(private)
	fault_next: Fault

	inject_fault :: proc(f: Fault) {
		fault_next = f
	}

	// Each runs once when publication reaches it, with the pinned directory and the
	// stage name: after the stage is made, and before it is checked for the rename.
	@(private)
	stage_made, stage_written: proc(dir: i32, name: cstring)

	// Each runs once in the next input snapshot, with the pinned input directory and
	// the leaf: after the leaf is opened, and after the open file is described.
	@(private)
	input_opened, input_described: proc(dir: i32, name: cstring)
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

Store :: struct {
	dir:      i32,
	dir_meta: Meta,
	path_buf: [MAX_PATH_BYTES + 1]u8,
	path_n:   int,
	img:      Image,
	id:       Digest,
	head:     Digest, // checksum of the encoded head on disk
	mode:     Mode,
	pending:  Image, // candidate of an ambiguous publication
	pending_head: Digest,
	open:     bool,
}

store_path :: proc(s: ^Store) -> string {
	return string(s.path_buf[:s.path_n])
}

store_close :: proc(s: ^Store) {
	if s.open {
		close_fd(s.dir) // closing the descriptor releases the lock
		s.dir = -1
		s.open = false
	}
}

@(private)
lock_dir :: proc(fd: i32) -> Reason {
	for _ in 0 ..< 400 {
		if fs_flock(fd, 2 | 4) == 0 {return .None} // LOCK_EX | LOCK_NB
		err := fs_errno()^
		if err == EINTR {continue}
		if err != EWOULDBLOCK {return .IO}
		fs_usleep(5000)
	}
	return .Busy
}

// Is the directory empty apart from "." and "..".
@(private)
dir_empty :: proc(fd: i32) -> (empty: bool, ok: bool) {
	dup := posix.dup(posix.FD(fd))
	if dup < 0 {return false, false}
	d := posix.fdopendir(dup)
	if d == nil {
		posix.close(dup)
		return false, false
	}
	defer posix.closedir(d)
	posix.rewinddir(d)
	if fault_hit(.Stale_Errno) {fs_errno()^ = EIO}
	dots := 0
	for {
		// readdir returns nil both at the end and on a failure; only errno tells.
		fs_errno()^ = 0
		ent: ^posix.dirent
		if dots == 2 && fault_hit(.List_Directory) {
			fs_errno()^ = EIO
		} else {
			ent = posix.readdir(d)
		}
		if ent == nil {
			ended := fs_errno()^ == 0
			return ended, ended
		}
		name := cstring(rawptr(&ent.d_name[0]))
		if name != "." && name != ".." {return false, true}
		dots += 1
	}
}

// Read and validate the head under the lock. Never creates.
@(private)
read_head :: proc(s: ^Store, buf: []u8) -> (n: int, why: Reason) {
	c := cname(STORE_FILE)
	_, ok, found := named_meta(s.dir, cptr(&c))
	if !ok {return 0, .IO}
	if !found {return 0, .Missing}
	fd := i32(posix.openat(posix.FD(s.dir), cptr(&c), {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return 0, open_error()}
	defer close_fd(fd)
	m, mok := fd_meta(fd)
	if !mok || m.mode != MODE_FILE_PRIVATE || m.links != 1 || m.uid != u32(posix.geteuid()) || m.device != s.dir_meta.device || !fd_acl_none(fd) {
		return 0, .Unsafe
	}
	nm, nok, nfound := named_meta(s.dir, cptr(&c))
	if !nok || !nfound || nm.inode != m.inode || nm.device != m.device {return 0, .Unsafe}
	if m.size == 0 || m.size > MAX_STORE_BYTES {return 0, .Corrupt}
	got, rok := read_fd_exact(fd, buf[:m.size + 1])
	if !rok {return 0, .IO}
	if u64(got) != m.size {return 0, .Corrupt}
	m2, ok2 := fd_meta(fd)
	nm2, nok2, nfound2 := named_meta(s.dir, cptr(&c))
	if !ok2 || m2.size != m.size || m2.inode != m.inode || !nok2 || !nfound2 || nm2.inode != m.inode || nm2.links != 1 {return 0, .Unsafe}
	return got, .None
}

@(private)
load_head :: proc(s: ^Store) -> Reason {
	buf: [MAX_STORE_BYTES + 1]u8
	n, why := read_head(s, buf[:])
	if why != .None {return why}
	img, dwhy := decode(buf[:n])
	if dwhy != .None {return dwhy}
	if img.header.owner != u32(posix.geteuid()) {return .Wrong_Owner}
	if img.header.device != s.dir_meta.device || img.header.inode != s.dir_meta.inode {return .Wrong_Store}
	s.img = img
	s.id = store_id(img.header)
	s.head = sha256(buf[:n])
	return .None
}

// Open an existing store under the exclusive lock, or create the first snapshot of an
// empty directory. expected_id, when set, must equal the public store identity.
store_open :: proc(s: ^Store, path: string, create: bool) -> Reason {
	s^ = {}
	s.dir = -1
	fd, meta, why := walk_private_dir(path)
	if why != .None {return why}
	s.dir = fd
	s.dir_meta = meta
	s.open = true
	copy(s.path_buf[:], path)
	s.path_n = len(path)
	if lw := lock_dir(fd); lw != .None {
		store_close(s)
		return lw
	}
	// Identity again under the lock.
	m2, ok := dir_private(fd)
	if !ok || m2.inode != meta.inode || m2.device != meta.device || !getpath_equals(fd, path) {
		store_close(s)
		return .Unsafe
	}
	if create {
		empty, eok := dir_empty(fd)
		if !eok {
			store_close(s)
			return .IO
		}
		if !empty {
			store_close(s)
			return .Exists
		}
		h := Header {
			owner  = u32(posix.geteuid()),
			device = meta.device,
			inode  = meta.inode,
		}
		a, b := rand.uint64(crypto.random_generator()), rand.uint64(crypto.random_generator())
		for i in 0 ..< 8 {
			h.incarnation[i] = u8((a >> uint(8 * i)) & 255)
			h.incarnation[8 + i] = u8((b >> uint(8 * i)) & 255)
		}
		s.img = fresh_image(h)
		s.id = store_id(h)
		if p, pwhy := publish(s, s.img, true); p != .Done {
			store_close(s)
			if pwhy == .None {return .IO}
			return pwhy
		}
		return .None
	}
	if lw := load_head(s); lw != .None {
		store_close(s)
		return lw
	}
	return .None
}

// Numbers the stage names of this process. Stores in other threads share it, so
// it is only taken with an atomic add.
@(private)
staging_seq: u32

// Publish next as the head: complete private sibling, sync, recheck bindings, atomic
// rename, directory sync, readback. exclusive refuses an existing head. Failure before
// the rename leaves the head unchanged and returns .Failed.
publish :: proc(s: ^Store, next: Image, exclusive: bool) -> (p: Publish, why: Reason) {
	image: [IMAGE_BYTES]u8
	n := encode(next, image[:])
	if n != IMAGE_BYTES {return .Failed, .IO}
	candidate := sha256(image[:n])
	// The candidate must decode to what is being published.
	if back, dwhy := decode(image[:n]); dwhy != .None || back != next {return .Failed, .Corrupt}
	if !exclusive {
		// Expected head: still the one this handle read.
		buf: [MAX_STORE_BYTES + 1]u8
		hn, hwhy := read_head(s, buf[:])
		if hwhy != .None {return .Failed, hwhy}
		if sha256(buf[:hn]) != s.head {return .Failed, .Stale}
	}
	pid: [20]u8
	stage: Cname
	fd: i32 = -1
	for _ in 0 ..< 8 {
		number := sync.atomic_add(&staging_seq, 1) + 1
		seq: [20]u8
		pid_text := format_u64(&pid, u64(posix.getpid()))
		seq_text := format_u64(&seq, u64(number))
		raw: [96]u8
		i := copy(raw[:], ".connectors.store.")
		i += copy(raw[i:], pid_text)
		raw[i] = '.'
		i += 1
		i += copy(raw[i:], seq_text)
		stage = cname(string(raw[:i]))
		if !stage.ok {return .Failed, .IO}
		if fault_hit(.Create) {return .Failed, .IO}
		fd = i32(posix.openat(posix.FD(s.dir), cptr(&stage), {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {break}
		if fs_errno()^ != EEXIST {return .Failed, .IO}
	}
	if fd < 0 {return .Failed, .IO}
	defer close_fd(fd)
	// Only a stage proven to be ours is removed: the directory is still the pinned
	// private one and the name still leads to the file that is open. Any other name is
	// left alone, and a stage that cannot be proven stays behind.
	fail :: proc(st: ^Store, name: ^Cname, opened: i32, w: Reason) -> (Publish, Reason) {
		dm, dok := dir_private(st.dir)
		sm, sok := fd_meta(opened)
		nm, nok, nfound := named_meta(st.dir, cptr(name))
		if dok && dm.device == st.dir_meta.device && dm.inode == st.dir_meta.inode &&
		   sok && nok && nfound && nm.device == sm.device && nm.inode == sm.inode {
			_ = posix.unlinkat(posix.FD(st.dir), cptr(name), {})
		}
		return .Failed, w
	}
	if posix.fchmod(posix.FD(fd), transmute(posix.mode_t)u16(0o600)) != .OK {return fail(s, &stage, fd, .IO)}
	sm0, sok0 := fd_meta(fd)
	if !sok0 || sm0.mode != MODE_FILE_PRIVATE || sm0.links != 1 || sm0.device != s.dir_meta.device || !fd_acl_none(fd) {return fail(s, &stage, fd, .Unsafe)}
	when FAULTS {
		if hook := stage_made; hook != nil {
			stage_made = nil
			hook(s.dir, cptr(&stage))
		}
	}
	if fault_hit(.Write) {
		_ = write_fd_all(fd, image[:n / 2])
		return fail(s, &stage, fd, .IO)
	}
	if !write_fd_all(fd, image[:n]) {return fail(s, &stage, fd, .IO)}
	if fault_hit(.File_Sync) || posix.fsync(posix.FD(fd)) != .OK || !fullsync(fd) {return fail(s, &stage, fd, .IO)}
	when FAULTS {
		if hook := stage_written; hook != nil {
			stage_written = nil
			hook(s.dir, cptr(&stage))
		}
	}
	// Recheck: directory still the pinned private one, stage still ours.
	dm, dok := dir_private(s.dir)
	if !dok || dm.inode != s.dir_meta.inode || dm.device != s.dir_meta.device || !getpath_equals(s.dir, store_path(s)) {return fail(s, &stage, fd, .Unsafe)}
	sm, sok := fd_meta(fd)
	nm, nok, nfound := named_meta(s.dir, cptr(&stage))
	if !sok || !nok || !nfound || nm.device != sm.device || nm.inode != sm.inode || nm.size != u64(n) || sm.size != u64(n) {return fail(s, &stage, fd, .Unsafe)}
	target := cname(STORE_FILE)
	if fault_hit(.Rename) {return fail(s, &stage, fd, .IO)}
	if exclusive {
		if fs_renameatx(s.dir, cptr(&stage), s.dir, cptr(&target), RENAME_EXCL) != 0 {
			if fs_errno()^ == EEXIST {return fail(s, &stage, fd, .Exists)}
			return fail(s, &stage, fd, .IO)
		}
	} else if posix.renameat(posix.FD(s.dir), cptr(&stage), posix.FD(s.dir), cptr(&target)) != .OK {
		return fail(s, &stage, fd, .IO)
	}
	// From here on the head may be the new one. Nothing is confirmed without readback.
	s.pending = next
	s.pending_head = candidate
	if fault_hit(.Rename_Ack) || fault_hit(.Dir_Sync) || posix.fsync(posix.FD(s.dir)) != .OK {
		s.mode = .Unknown
		return .Ambiguous, .Unknown_Write
	}
	buf: [MAX_STORE_BYTES + 1]u8
	hn, hwhy := read_head(s, buf[:])
	if fault_hit(.Readback) || hwhy != .None || sha256(buf[:hn]) != candidate {
		s.mode = .Unknown
		return .Ambiguous, .Unknown_Write
	}
	s.img = next
	s.id = store_id(next.header)
	s.head = candidate
	return .Done, .None
}

// Locked reopen after an ambiguous publication. The winning head must validate and equal
// exactly the old or the new complete state. Anything else stays unresolved.
store_reopen :: proc(s: ^Store) -> (Observed, Reason) {
	if s.mode != .Unknown {return .Other, .Bad_State}
	if fault_hit(.Readback) {return .Other, .Corrupt}
	buf: [MAX_STORE_BYTES + 1]u8
	n, why := read_head(s, buf[:])
	if why != .None {return .Other, why}
	if _, dwhy := decode(buf[:n]); dwhy != .None {return .Other, dwhy}
	sum := sha256(buf[:n])
	if sum == s.head {
		s.mode = .Ready
		return .Old, .None
	}
	if sum == s.pending_head {
		s.img = s.pending
		s.head = s.pending_head
		s.mode = .Ready
		return .New, .None
	}
	return .Other, .Corrupt
}

@(private)
format_u64 :: proc(buf: ^[20]u8, v: u64) -> string {
	i := len(buf)
	x := v
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {break}
	}
	return string(buf[i:])
}
