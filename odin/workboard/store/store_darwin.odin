#+build darwin
package store

// Private Darwin storage for one workboard directory. The caller supplies an
// already opened directory descriptor; this package never resolves a global
// path, reads the environment or touches any other directory. Reads create no
// files. Writers hold an exclusive flock on the directory, reload the image,
// check the expected version, validate and encode the candidate completely,
// then publish through an exclusive same-directory stage and an atomic rename.

import wb ".."
import "core:c"
import "core:crypto"
import "core:mem"
import "core:sys/posix"

foreign import wb_libc "system:c"

@(default_calling_convention = "c")
foreign wb_libc {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	sys_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	sys_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	sys_flock :: proc(fd: i32, op: i32) -> i32 ---
}

IMAGE_NAME :: "board.img"
STAGE_PREFIX :: "board.stage."
// Publication boundaries numbered for fault injection: stage created, data
// written, file synced, before rename (all prepublish), after rename, after
// directory sync, after final full sync (all indeterminate).
CUT_POINTS :: 7

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
EEXIST :: 17
@(private)
EWOULDBLOCK :: 35

// Verification-only read barrier. It is false in every normal build, then the
// barrier type is empty and no branch of it exists. A verification build sets it
// with -define:WORKBOARD_READ_BARRIER=true. The barrier belongs to one handle,
// fires at most once and only inside snapshot, after the image bytes were read
// and before the final identity check that confirms the read point.
READ_BARRIER :: #config(WORKBOARD_READ_BARRIER, false)

when READ_BARRIER {
	Read_Barrier :: struct {
		fire:  proc(ctx: rawptr),
		ctx:   rawptr,
		live:  bool, // inside a snapshot
		spent: bool,
	}
} else {
	Read_Barrier :: struct {}
}

// A handle owns an independent descriptor for one private directory.
Store :: struct {
	allocator:    mem.Allocator,
	dir:          i32,
	device:       u64,
	inode:        u64,
	// Test control for the real publication path: fail at the nth boundary of
	// the next write (zero disables). Boundaries one to four leave the old
	// image; five to seven report Indeterminate.
	cut:          int,
	needs_reload: bool,
	steps:        int,
	// The last load was refused because a writer published a newer image over
	// the one being read.
	replaced:     bool,
	// Test control: the confirming read after an external reference
	// publication fails.
	readback_fault: bool,
	// Test control: the numbers of the next stage names, so a test can plant every
	// name one write will try. nil draws them from the system.
	stage_number: proc "contextless" () -> u64,
	barrier:      Read_Barrier,
}

// Arm the barrier of this handle. Only a verification build has it.
when READ_BARRIER {
	set_read_barrier :: proc(s: ^Store, fire: proc(ctx: rawptr), ctx: rawptr) {
		s.barrier = Read_Barrier{fire = fire, ctx = ctx}
	}
}

@(private)
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	for attempt in 0 ..= 16 {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK {
			if st.st_size < 0 {return {}, false}
			return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true
		}
		if sys_errno()^ != EINTR || attempt == 16 {return {}, false}
	}
	return {}, false
}

@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, ok: bool) {
	for attempt in 0 ..= 16 {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
			if st.st_size < 0 {return {}, true, false}
			return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true, true
		}
		err := sys_errno()^
		if err == ENOENT {return {}, false, true}
		if err != EINTR || attempt == 16 {return {}, false, false}
	}
	return {}, false, false
}

// No granting ACL on the descriptor. ENOENT is the only proof of absence.
@(private)
acl_private :: proc(fd: i32) -> bool {
	for attempt in 0 ..= 16 {
		acl := sys_acl_get(fd, 0x100)
		if acl != nil {
			sys_acl_free(acl)
			return false
		}
		err := sys_errno()^
		if err == ENOENT {return true}
		if err != EINTR || attempt == 16 {return false}
	}
	return false
}

@(private)
dir_ok :: proc(m: Meta) -> bool {
	return m.mode == 0o040700 && m.uid == u32(posix.geteuid()) && m.device != 0 && m.inode != 0
}

@(private)
file_ok :: proc(m: Meta, device: u64) -> bool {
	return m.mode == 0o100600 && m.links == 1 && m.uid == u32(posix.geteuid()) && m.device == device && m.inode != 0
}

// Open an independent handle on a private 0700 directory the caller owns.
// The caller's descriptor stays the caller's.
open :: proc(dir_fd: i32, allocator := context.allocator) -> (s: ^Store, why: wb.Reason) {
	if dir_fd < 0 {return nil, .Invalid}
	given, gok := fd_meta(dir_fd)
	if !gok || !dir_ok(given) || !acl_private(dir_fd) {return nil, .Unsafe_Path}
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
	st^ = Store{allocator = allocator, dir = own, device = m.device, inode = m.inode}
	return st, .None
}

close :: proc(s: ^Store) {
	_ = close_checked(s)
}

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
			if sys_errno()^ != EINTR || interrupted >= 16 {return false}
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
			if sys_errno()^ != EINTR || interrupted >= 16 {return false}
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
fullsync :: proc(fd: i32) -> wb.Reason {
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(51)) == 0 {return .None}
	switch sys_errno()^ {
	case 45, 102, 22: return .Unsupported
	case: return .IO
	}
}

// A private image of this store that may already be unlinked.
@(private)
private_image :: proc(m: Meta, device: u64) -> bool {
	return m.mode == 0o100600 && m.links <= 1 && m.uid == u32(posix.geteuid()) && m.device == device && m.inode != 0
}

// A writer publishes by renaming a new image over the name: the name no longer
// holds the image seen here, and what it holds now is a private image too.
@(private)
superseded :: proc(s: ^Store, seen: Meta) -> bool {
	named, found, ok := named_meta(s.dir, IMAGE_NAME)
	return ok && found && named.inode != seen.inode && file_ok(named, s.device)
}

// Load the current complete image. A missing file is the empty version zero
// store and nothing is created.
@(private)
load :: proc(s: ^Store, allocator: mem.Allocator) -> (state: wb.State, why: wb.Reason) {
	s.replaced = false
	before, found, ok := named_meta(s.dir, IMAGE_NAME)
	if !ok {return {}, .IO}
	if !found {
		empty := wb.state_init(allocator)
		empty.handover.device, empty.handover.inode = s.device, s.inode
		return empty, .None
	}
	if !file_ok(before, s.device) {return {}, .Unsafe_Path}
	if before.size > wb.MAX_IMAGE {return {}, .Corrupt}
	fd := i32(posix.openat(posix.FD(s.dir), IMAGE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		if sys_errno()^ == 62 {return {}, .Unsafe_Path}
		return {}, .IO
	}
	defer posix.close(posix.FD(fd))
	opened, mok := fd_meta(fd)
	if !mok || !file_ok(opened, s.device) || opened.inode != before.inode || opened.size != before.size || !acl_private(fd) {
		s.replaced = mok && private_image(opened, s.device) && (opened.inode != before.inode || opened.links == 0) &&
			acl_private(fd) && superseded(s, before)
		return {}, .Unsafe_Path
	}
	buf, err := make([]u8, int(before.size), allocator)
	if err != .None {return {}, .Out_Of_Memory}
	defer delete(buf, allocator)
	if !read_all(fd, buf) {return {}, .IO}
	when READ_BARRIER {
		if s.barrier.live && !s.barrier.spent && s.barrier.fire != nil {
			s.barrier.spent = true
			s.barrier.fire(s.barrier.ctx)
		}
	}
	after, aok := fd_meta(fd)
	named, nfound, nok := named_meta(s.dir, IMAGE_NAME)
	if !aok || !nok || !nfound || after.size != before.size || named.inode != opened.inode || named.device != opened.device || !file_ok(named, s.device) {
		s.replaced = aok && private_image(after, s.device) && after.size == before.size && superseded(s, opened)
		return {}, .Unsafe_Path
	}
	state, why = decode_image(buf, allocator, true)
	if why != .None {return}
	// Attempt records are bound to one directory too.
	for &rec in state.attempts {
		if rec.source.device != s.device || rec.source.inode != s.inode {
			wb.state_release(&state)
			return {}, .Foreign_Store
		}
	}
	// A managed image is bound to one directory. A copy elsewhere is refused.
	if state.handover.bound {
		if state.handover.device != s.device || state.handover.inode != s.inode {
			wb.state_release(&state)
			return {}, .Foreign_Store
		}
	} else {
		state.handover.device, state.handover.inode = s.device, s.inode
	}
	return state, .None
}

// Take the same exclusive nonblocking directory lock that every edit takes. A
// caller that must keep its own commit atomic with a board decision holds it
// until its commit is confirmed. Each handle owns an independent lock
// description, so two handles in one process exclude each other.
lock :: proc(s: ^Store) -> wb.Reason {
	if sys_flock(s.dir, 2 | 4) != 0 {
		if sys_errno()^ == EWOULDBLOCK {return .Busy}
		return .IO
	}
	return .None
}

unlock :: proc(s: ^Store) {
	sys_flock(s.dir, 8)
}

// The handle's own private directory descriptor. Borrowed, never closed by
// the caller.
dir_fd :: proc(s: ^Store) -> i32 {
	return s.dir
}

// Directory identity of the open store, for signing offline.
identity :: proc(s: ^Store) -> (device, inode: u64) {
	return s.device, s.inode
}

// Reload the committed image as a caller-owned state. Clears a pending
// Indeterminate result because the caller now sees the durable image.
snapshot :: proc(s: ^Store, allocator := context.allocator) -> (state: wb.State, why: wb.Reason) {
	when READ_BARRIER {s.barrier.live = true}
	state, why = load(s, allocator)
	when READ_BARRIER {s.barrier.live = false}
	if why == .None {s.needs_reload = false}
	return
}

// snapshot for a caller that can read everything again. replaced reports a
// refusal whose only cause is a newer image published over the one being read;
// every other refusal keeps replaced false. why is as from snapshot.
snapshot_or_replaced :: proc(s: ^Store, allocator := context.allocator) -> (state: wb.State, replaced: bool, why: wb.Reason) {
	state, why = snapshot(s, allocator)
	return state, why != .None && s.replaced, why
}

Lookup_Query :: struct {
	topic: wb.Topic_ID,
}
List_Query :: struct {
	topic:  Maybe(wb.Topic_ID),
	status: Maybe(wb.Status),
}
Children_Query :: struct {
	parent: wb.Task_ID,
}
Board_Query :: struct {
	parent: wb.Task_ID,
}
Lanes_Query :: struct {
	topic: wb.Topic_ID,
}
Detail_Query :: struct {
	id: wb.Task_ID,
}

Query :: union {
	Lookup_Query,
	List_Query,
	Children_Query,
	Board_Query,
	Lanes_Query,
	Detail_Query,
}

// A reply owns the image its rows borrow titles from until reply_release.
Reply :: struct {
	reason:  wb.Reason,
	version: u64,
	lookup:  wb.Topic_Lookup,
	anchor:  wb.Task_ID,
	rows:    wb.Rows,
	detail:  wb.Detail,
	state:   wb.State,
}

reply_release :: proc(r: ^Reply) {
	wb.rows_release(&r.rows)
	wb.detail_release(&r.detail)
	wb.state_release(&r.state)
	r^ = {}
}

read :: proc(s: ^Store, q: Query, allocator := context.allocator) -> (r: Reply) {
	state, why := snapshot(s, allocator)
	if why != .None {
		r.reason = why
		return
	}
	r.state = state
	r.version = state.version
	switch c in q {
	case Lookup_Query: r.lookup, r.anchor = wb.topic_lookup(&r.state, c.topic)
	case List_Query: r.rows, r.reason = wb.list(&r.state, c.topic, c.status, allocator)
	case Children_Query: r.rows, r.reason = wb.children(&r.state, c.parent, allocator)
	case Board_Query: r.rows, r.reason = wb.board(&r.state, c.parent, allocator)
	case Lanes_Query: r.rows, r.reason = wb.lanes(&r.state, c.topic, allocator)
	case Detail_Query: r.detail, r.reason = wb.detail(&r.state, c.id, allocator)
	case: r.reason = .Invalid
	}
	return
}

@(private)
posix_open_image :: proc(dir: i32) -> posix.FD {
	return posix.openat(posix.FD(dir), IMAGE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})
}

@(private)
posix_close :: proc(fd: i32) {
	posix.close(posix.FD(fd))
}

@(private)
sync_fd :: proc(fd: i32) -> bool {
	return posix.fsync(posix.FD(fd)) == .OK
}

@(private)
cut_here :: proc(s: ^Store) -> bool {
	s.steps += 1
	return s.cut != 0 && s.steps == s.cut
}

@(private)
stage_name :: proc(buf: ^[96]u8, version: u64, nonce: u64) -> cstring {
	n := copy(buf[:], STAGE_PREFIX)
	put :: proc(out: ^[96]u8, at: ^int, v: u64) {
		digits: [20]u8
		k := 0
		x := v
		for {
			digits[k] = u8('0' + x % 10)
			k += 1
			x /= 10
			if x == 0 {break}
		}
		for k > 0 {
			k -= 1
			out[at^] = digits[k]
			at^ += 1
		}
	}
	put(buf, &n, version)
	buf[n] = '.'
	n += 1
	put(buf, &n, nonce)
	buf[n] = 0
	return cstring(&buf[0])
}

// Remove a stage only while its name still holds the file this writer created.
@(private)
remove_stage :: proc(s: ^Store, name: cstring, staged: Meta) {
	named, found, ok := named_meta(s.dir, name)
	if ok && found && named.inode == staged.inode && named.device == staged.device {
		_ = posix.unlinkat(posix.FD(s.dir), name, {})
	}
}

// Publish a fully encoded image. Failure before the rename leaves the old
// image; failure after it is Indeterminate and requires a reload.
@(private)
publish :: proc(s: ^Store, image: []u8, version: u64) -> wb.Reason {
	s.steps = 0
	name_buf: [96]u8
	fd: i32 = -1
	name: cstring
	// A random name, so that stages an earlier process left behind cannot use up
	// the attempts of a new handle.
	for _ in 0 ..< 16 {
		nonce: u64
		if s.stage_number != nil {
			nonce = s.stage_number()
		} else {
			crypto.rand_bytes(mem.ptr_to_bytes(&nonce))
		}
		name = stage_name(&name_buf, version, nonce)
		fd = i32(posix.openat(posix.FD(s.dir), name, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
		if fd >= 0 {break}
		if sys_errno()^ != EEXIST {return .IO}
	}
	if fd < 0 {return .Busy}
	defer posix.close(posix.FD(fd))
	staged, mok := fd_meta(fd)
	// This call created the stage. Until the rename it is removed again, so a
	// failed write leaves nothing behind.
	unpublished := true
	defer if unpublished && mok {remove_stage(s, name, staged)}
	if !mok || !file_ok(staged, s.device) || !acl_private(fd) {return .Unsafe_Path}
	if cut_here(s) {return .IO}
	if !write_all(fd, image) {return .IO}
	if cut_here(s) {return .IO}
	if posix.fsync(posix.FD(fd)) != .OK {return .IO}
	if r := fullsync(fd); r != .None {return r}
	if cut_here(s) {return .IO}
	// Identity of descriptor and name immediately before publication.
	named, nfound, nok := named_meta(s.dir, name)
	if !nok || !nfound || named.inode != staged.inode || named.device != staged.device || !file_ok(named, s.device) {return .Unsafe_Path}
	when wb.MUTANT != "premature_publish" {
		if cut_here(s) {return .IO}
	}
	if posix.renameat(posix.FD(s.dir), name, posix.FD(s.dir), IMAGE_NAME) != .OK {return .IO}
	unpublished = false
	when wb.MUTANT == "premature_publish" {
		if cut_here(s) {return .IO}
	}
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

// Apply one command under the directory writer lock. A stale expected
// version is detected on the freshly loaded image, before any edit.
apply :: proc(s: ^Store, expected_version: u64, cmd: wb.Command, allocator := context.allocator) -> (r: wb.Result) {
	return run_edit(s, Edit{expected = expected_version, cmd = cmd}, allocator)
}

// Apply one signed handover request under the same lock, reload, validation
// and publication path. The signature, identity, fences and evidence bytes
// are all checked inside the decision on the freshly loaded image.
handover_apply :: proc(s: ^Store, expected_version: u64, req: wb.Request, sig: wb.Signature, allocator := context.allocator) -> (r: wb.Result) {
	return run_edit(s, Edit{expected = expected_version, req = req, sig = sig, signed = true}, allocator)
}

@(private)
Edit :: struct {
	expected: u64,
	cmd:      wb.Command,
	req:      wb.Request,
	sig:      wb.Signature,
	signed:   bool,
}

@(private)
run_edit :: proc(s: ^Store, edit: Edit, allocator: mem.Allocator) -> (r: wb.Result) {
	if s.needs_reload {
		r.reason = .Indeterminate
		return
	}
	if sys_flock(s.dir, 2 | 4) != 0 {
		r.reason = .IO
		if sys_errno()^ == EWOULDBLOCK {r.reason = .Busy}
		return
	}
	defer sys_flock(s.dir, 8)
	state, why := load(s, allocator)
	if why != .None {
		r.reason = why
		return
	}
	defer wb.state_release(&state)
	if edit.signed {
		r = wb.handover_apply(&state, edit.expected, edit.req, edit.sig)
	} else {
		r = wb.apply(&state, edit.expected, edit.cmd)
	}
	if r.reason != .None || !r.changed {return}
	image, ierr := encode_image(&state, allocator)
	if ierr != .None {
		r.reason = ierr
		r.changed = false
		r.version = state.version - 1
		return
	}
	defer delete(image, allocator)
	if pr := publish(s, image, state.version); pr != .None {
		r.reason = pr
		r.changed = pr == .Indeterminate
		if pr != .Indeterminate {r.version = state.version - 1}
		return
	}
	if !edit.signed {
		if _, external := edit.cmd.(wb.Add_External); external && !confirm_image(s, image, allocator) {
			s.needs_reload = true
			r.reason = .Indeterminate
		}
	}
	return
}

// Read the complete committed image back under the writer lock. The bytes
// carry the version, so equality confirms both.
@(private)
confirm_image :: proc(s: ^Store, image: []u8, allocator: mem.Allocator) -> bool {
	if s.readback_fault {return false}
	fd := i32(posix_open_image(s.dir))
	if fd < 0 {return false}
	defer posix_close(fd)
	m, ok := fd_meta(fd)
	if !ok || !file_ok(m, s.device) || m.size != u64(len(image)) || !acl_private(fd) {return false}
	buf, err := make([]u8, len(image), allocator)
	if err != .None {return false}
	defer delete(buf, allocator)
	return read_all(fd, buf) && string(buf) == string(image)
}
