#+build darwin
package topicstore

// Private Darwin storage for one topic-policy directory. The caller owns a
// private 0700 directory and passes its descriptor; nothing here resolves a
// global path, reads the environment or touches any other directory. Each call
// opens its own descriptor, takes a nonblocking directory flock (shared for
// reads, exclusive for writes through acknowledgement), reloads and validates
// the whole image, decides with the pure package, and publishes through one
// reserved stage plus an atomic rename. Reads create, repair and delete nothing.

import tp ".."
import "core:c"
import "core:mem"
import "core:sys/posix"

foreign import tp_libc "system:c"

@(default_calling_convention = "c")
foreign tp_libc {
	@(private, link_name = "__error")
	sys_errno :: proc() -> ^i32 ---
	@(private, link_name = "acl_get_fd_np")
	sys_acl_get :: proc(fd: i32, kind: i32) -> rawptr ---
	@(private, link_name = "acl_free")
	sys_acl_free :: proc(acl: rawptr) -> i32 ---
	@(private, link_name = "flock")
	sys_flock :: proc(fd: i32, op: i32) -> i32 ---
}

IMAGE_NAME :: "topics.img"
STAGE_NAME :: "topics.stage"
// Publication boundaries numbered for fault injection: stage created, data
// written, file synced, before rename (all prepublish: old image stays), after
// rename, after directory sync, after final full sync (all Indeterminate).
CUT_POINTS :: 7

@(private)
EINTR :: 4
@(private)
ENOENT :: 2
@(private)
EEXIST :: 17
@(private)
EWOULDBLOCK :: 35
@(private) EINTR_RETRIES :: 16

// Darwin syscall constants for the private directory and durable image.
@(private) ENOTSUP :: 45
@(private) EOPNOTSUPP :: 102
@(private) EINVAL :: 22
@(private) ELOOP :: 62
@(private) F_FULLFSYNC :: 51
@(private) ACL_TYPE_EXTENDED :: 0x100
@(private) LOCK_SH :: 1
@(private) LOCK_EX :: 2
@(private) LOCK_NB :: 4
@(private) LOCK_UN :: 8

// Test control for the real publication path. cut fails at that boundary of
// the next write (zero disables); die additionally ends the process there
// without cleanup, as a crash would.
Options :: struct {
	cut: int,
	die: bool,
}

@(private)
Meta :: struct {
	device, inode, links, size: u64,
	uid, mode:                  u32,
}

@(private)
meta_of :: proc(st: ^posix.stat_t) -> (Meta, bool) {
	if st.st_size < 0 {return {}, false}
	return Meta{u64(u32(st.st_dev)), u64(st.st_ino), u64(st.st_nlink), u64(st.st_size), u32(st.st_uid), u32(transmute(posix._mode_t)st.st_mode)}, true
}

@(private)
fd_meta :: proc(fd: i32) -> (m: Meta, ok: bool) {
	for attempt in 0 ..= EINTR_RETRIES {
		st: posix.stat_t
		if posix.fstat(posix.FD(fd), &st) == .OK {return meta_of(&st)}
		if sys_errno()^ != EINTR || attempt == EINTR_RETRIES {return {}, false}
	}
	return {}, false
}

@(private)
named_meta :: proc(dir: i32, name: cstring) -> (m: Meta, found: bool, ok: bool) {
	for attempt in 0 ..= EINTR_RETRIES {
		st: posix.stat_t
		if posix.fstatat(posix.FD(dir), name, &st, {.SYMLINK_NOFOLLOW}) == .OK {
			m, ok = meta_of(&st)
			return m, true, ok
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

// Check a scoped caller's already opened private directory. Path resolution
// and lifetime remain the caller's responsibility.
private_directory :: proc(fd: i32) -> bool {
	m, ok := fd_meta(fd)
	return ok && dir_ok(m) && acl_private(fd)
}

@(private)
file_ok :: proc(m: Meta, device: u64) -> bool {
	return m.mode == 0o100600 && m.links == 1 && m.uid == u32(posix.geteuid()) && m.device == device && m.inode != 0
}

// One call's private handle: its own directory descriptor and flock.
@(private)
Session :: struct {
	dir:    i32,
	device, inode: u64,
	locked: bool,
}

@(private)
begin :: proc(dir_fd: i32, exclusive: bool) -> (s: Session, why: tp.Reason) {
	if dir_fd < 0 {return {}, .Invalid}
	given, gok := fd_meta(dir_fd)
	if !gok || !dir_ok(given) || !acl_private(dir_fd) {return {}, .Unsafe}
	own := i32(posix.openat(posix.FD(dir_fd), ".", {.DIRECTORY, .NOFOLLOW, .CLOEXEC}))
	if own < 0 {return {}, .IO}
	m, mok := fd_meta(own)
	if !mok || !dir_ok(m) || m.device != given.device || m.inode != given.inode || !acl_private(own) {
		posix.close(posix.FD(own))
		return {}, .Unsafe
	}
	op: i32 = (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
	if sys_flock(own, op) != 0 {
		why = .IO
		if sys_errno()^ == EWOULDBLOCK {why = .Busy}
		posix.close(posix.FD(own))
		return {}, why
	}
	return Session{dir = own, device = m.device, inode = m.inode, locked = true}, .None
}

@(private)
finish :: proc(s: ^Session) {
	if s.locked {sys_flock(s.dir, LOCK_UN)}
	posix.close(posix.FD(s.dir))
	s^ = {}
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
fullsync :: proc(fd: i32) -> tp.Reason {
	if posix.fcntl(posix.FD(fd), transmute(posix.FCNTL_Cmd)i32(F_FULLFSYNC)) == 0 {return .None}
	switch sys_errno()^ {
	case ENOTSUP, EOPNOTSUPP, EINVAL: return .Unsupported
	case: return .IO
	}
}

// Load the committed image. A missing file is the empty unbound state and
// nothing is created. The caller owns the returned state (tp.state_free).
@(private)
load :: proc(s: ^Session, allocator: mem.Allocator, absent: ^bool = nil) -> (state: ^tp.State, why: tp.Reason) {
	before, found, ok := named_meta(s.dir, IMAGE_NAME)
	if !ok {return nil, .IO}
	if !found {
		st, sok := tp.state_new(allocator)
		if !sok {return nil, .Out_Of_Memory}
		if absent != nil {absent^ = true}
		return st, .None
	}
	if !file_ok(before, s.device) {return nil, .Unsafe}
	if before.size > MAX_IMAGE {return nil, .Corrupt}
	fd := i32(posix.openat(posix.FD(s.dir), IMAGE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {
		if sys_errno()^ == ELOOP {return nil, .Unsafe}
		return nil, .IO
	}
	defer if fd >= 0 {posix.close(posix.FD(fd))}
	opened, mok := fd_meta(fd)
	if !mok || !file_ok(opened, s.device) || opened.inode != before.inode || opened.size != before.size || !acl_private(fd) {
		return nil, .Unsafe
	}
	buf, err := make([]u8, int(before.size), allocator)
	if err != .None {return nil, .Out_Of_Memory}
	defer delete(buf, allocator)
	if !read_all(fd, buf) {return nil, .IO}
	after, aok := fd_meta(fd)
	named, nfound, nok := named_meta(s.dir, IMAGE_NAME)
	if !aok || !nok || !nfound || after.size != before.size || named.inode != opened.inode || named.device != opened.device || !file_ok(named, s.device) {
		return nil, .Unsafe
	}
	closed := posix.close(posix.FD(fd))
	fd = -1
	if closed != .OK {return nil, .IO}
	state, why = decode(buf, allocator)
	if why != .None {return nil, why}
	if state.n_permissions != 0 {
		bound := &state.permissions[0].pin.scope
		if bound.device != s.device || bound.inode != s.inode {
			tp.state_free(state)
			return nil, .Scope_Mismatch
		}
	}
	return state, .None
}

@(private)
Fault :: struct {
	opts:  Options,
	steps: int,
}

// True when this boundary is the injected one. With die the process ends here.
@(private)
cut_here :: proc(f: ^Fault) -> bool {
	f.steps += 1
	if f.opts.cut == 0 || f.steps != f.opts.cut {return false}
	if f.opts.die {posix._exit(87)}
	return true
}

// Publish a fully encoded image. Failure before the rename keeps the old
// image and best-effort discards our stage; later failure is Indeterminate.
@(private)
publish :: proc(s: ^Session, image: []u8, opts: Options, ctx: rawptr = nil, recheck: Permission_Recheck = nil) -> tp.Reason {
	f := Fault{opts = opts}
	// A validated private orphan stage from a crashed writer is discarded only
	// now, after the candidate was fully validated and encoded.
	old, ofound, ook := named_meta(s.dir, STAGE_NAME)
	if !ook {return .IO}
	if ofound {
		if !file_ok(old, s.device) {return .Unsafe}
		if posix.unlinkat(posix.FD(s.dir), STAGE_NAME, {}) != .OK {return .IO}
	}
	fd := i32(posix.openat(posix.FD(s.dir), STAGE_NAME, {.CREAT, .EXCL, .WRONLY, .NOFOLLOW, .CLOEXEC, .NONBLOCK}, transmute(posix.mode_t)u16(0o600)))
	if fd < 0 {return sys_errno()^ == EEXIST ? .Busy : .IO}
	defer if fd >= 0 {posix.close(posix.FD(fd))}
	discard :: proc(s: ^Session) {_ = posix.unlinkat(posix.FD(s.dir), STAGE_NAME, {})}
	staged, mok := fd_meta(fd)
	if !mok || !file_ok(staged, s.device) || !acl_private(fd) {discard(s);return .Unsafe}
	if cut_here(&f) {discard(s);return .IO}
	if !write_all(fd, image) {discard(s);return .IO}
	if cut_here(&f) {discard(s);return .IO}
	if posix.fsync(posix.FD(fd)) != .OK {discard(s);return .IO}
	if r := fullsync(fd); r != .None {discard(s);return r}
	if cut_here(&f) {discard(s);return .IO}
	if recheck != nil && !recheck(ctx) {discard(s);return .Stale}
	named, nfound, nok := named_meta(s.dir, STAGE_NAME)
	if !nok || !nfound || named.inode != staged.inode || named.device != staged.device || !file_ok(named, s.device) {discard(s);return .Unsafe}
	if cut_here(&f) {discard(s);return .IO}
	if posix.renameat(posix.FD(s.dir), STAGE_NAME, posix.FD(s.dir), IMAGE_NAME) != .OK {discard(s);return .IO}
	if cut_here(&f) {return .Indeterminate}
	if posix.fsync(posix.FD(s.dir)) != .OK {return .Indeterminate}
	if cut_here(&f) {return .Indeterminate}
	if fullsync(fd) != .None {return .Indeterminate}
	if cut_here(&f) {return .Indeterminate}
	final, final_found, final_ok := named_meta(s.dir, IMAGE_NAME)
	if !final_ok || !final_found || final.inode != staged.inode || final.size != u64(len(image)) || !file_ok(final, s.device) {return .Indeterminate}
	closed := posix.close(posix.FD(fd))
	fd = -1
	return .None if closed == .OK else .Indeterminate
}

// Renewed durability barriers before an uncertain commit is confirmed.
@(private)
barrier :: proc(s: ^Session) -> tp.Reason {
	fd := i32(posix.openat(posix.FD(s.dir), IMAGE_NAME, {.NOFOLLOW, .CLOEXEC, .NONBLOCK}))
	if fd < 0 {return .Indeterminate}
	defer if fd >= 0 {posix.close(posix.FD(fd))}
	m, ok := fd_meta(fd)
	if !ok || !file_ok(m, s.device) {return .Indeterminate}
	if posix.fsync(posix.FD(fd)) != .OK || fullsync(fd) != .None || posix.fsync(posix.FD(s.dir)) != .OK {return .Indeterminate}
	closed := posix.close(posix.FD(fd))
	fd = -1
	return .None if closed == .OK else .Indeterminate
}

// Run a read-only function against the committed state under a shared lock.
@(private)
reading :: proc(dir_fd: i32, allocator: mem.Allocator) -> (sess: Session, state: ^tp.State, why: tp.Reason) {
	sess, why = begin(dir_fd, false)
	if why != .None {return}
	state, why = load(&sess, allocator)
	if why != .None {finish(&sess)}
	return
}

get :: proc(dir_fd: i32, bot: tp.MainBot_ID, id: tp.Topic_ID, allocator := context.allocator) -> (v: tp.View, why: tp.Reason) {
	sess, st, w := reading(dir_fd, allocator)
	if w != .None {return {}, w}
	defer finish(&sess)
	defer tp.state_free(st)
	return tp.get(st, bot, id)
}

list :: proc(dir_fd: i32, bot: tp.MainBot_ID, out: ^[tp.MAX_TOPICS]tp.View, allocator := context.allocator) -> (n: int, why: tp.Reason) {
	sess, st, w := reading(dir_fd, allocator)
	if w != .None {return 0, w}
	defer finish(&sess)
	defer tp.state_free(st)
	return tp.list(st, bot, out)
}

history :: proc(dir_fd: i32, target: tp.Topic_ID, cur: tp.Cursor, limit: int, allocator := context.allocator) -> (p: tp.Page) {
	sess, st, w := reading(dir_fd, allocator)
	if w != .None {p.reason = w;return}
	defer finish(&sess)
	defer tp.state_free(st)
	return tp.history(st, target, cur, limit)
}

receipt :: proc(dir_fd: i32, bot: tp.MainBot_ID, target: tp.Topic_ID, key: tp.Key, request: tp.Request_ID, allocator := context.allocator) -> (rs: tp.Receipt_State, why: tp.Reason) {
	sess, st, w := reading(dir_fd, allocator)
	if w != .None {return .Absent, w}
	defer finish(&sess)
	defer tp.state_free(st)
	return tp.receipt_lookup(st, bot, target, key, request)
}

// The committed policy of one topic together with its directory identity.
Scoped_Policy :: struct {
	device, inode: u64,
	revision:      tp.Revision,
	life:          tp.Lifecycle,
	policy:        tp.Policy,
	repository:    tp.Repository,
	pristine:      bool,
}

// Run `use` while the shared policy lock is held, so no edit can change the
// observed policy until it returns. Records no admission, receipt or event.
// A contended directory is Busy. A missing topic never calls `use`.
with_policy :: proc(dir_fd: i32, bot: tp.MainBot_ID, id: tp.Topic_ID, ctx: rawptr, use: proc(ctx: rawptr, policy: Scoped_Policy), allocator := context.allocator) -> tp.Reason {
	return scoped_policy(dir_fd, bot, id, ctx, use, false, allocator)
}

// Local launch may distinguish a checked absent image from a missing topic.
with_local_policy :: proc(dir_fd: i32, bot: tp.MainBot_ID, id: tp.Topic_ID, ctx: rawptr, use: proc(ctx: rawptr, policy: Scoped_Policy), allocator := context.allocator) -> tp.Reason {
	return scoped_policy(dir_fd, bot, id, ctx, use, true, allocator)
}

@(private)
scoped_policy :: proc(dir_fd: i32, bot: tp.MainBot_ID, id: tp.Topic_ID, ctx: rawptr, use: proc(ctx: rawptr, policy: Scoped_Policy), local: bool, allocator: mem.Allocator) -> tp.Reason {
	sess, w := begin(dir_fd, false)
	if w != .None {return w}
	why := read_scoped_policy(&sess, bot, id, ctx, use, local, allocator)
	unlocked := sys_flock(sess.dir, LOCK_UN) == 0
	closed := posix.close(posix.FD(sess.dir)) == .OK
	if (local || why == .None) && (!unlocked || !closed) {return .IO}
	return why
}

@(private)
read_scoped_policy :: proc(sess: ^Session, bot: tp.MainBot_ID, id: tp.Topic_ID, ctx: rawptr, use: proc(ctx: rawptr, policy: Scoped_Policy), local: bool, allocator: mem.Allocator) -> tp.Reason {
	absent := false
	st, w := load(sess, allocator, &absent)
	if w != .None {return w}
	defer tp.state_free(st)
	pristine := local && absent && st.bot == 0
	view: tp.View
	if !pristine {
		why: tp.Reason
		view, why = tp.get(st, bot, id)
		if why != .None {return why}
	}
	m, ok := fd_meta(sess.dir)
	if !ok {return .IO}
	if pristine {
		use(ctx, Scoped_Policy{device = m.device, inode = m.inode, pristine = true})
		return .None
	}
	use(ctx, Scoped_Policy{device = m.device, inode = m.inode, revision = view.revision, life = view.life, policy = view.policy, repository = view.repository})
	return .None
}

// Commit candidate state `st` already changed in memory.
@(private)
commit :: proc(sess: ^Session, st: ^tp.State, allocator: mem.Allocator, opts: Options, ctx: rawptr = nil, recheck: Permission_Recheck = nil) -> tp.Reason {
	image, why := encode(st, allocator)
	if why != .None {return why}
	defer delete(image, allocator)
	return publish(sess, image, opts, ctx, recheck)
}

// Apply one edit under the exclusive writer fence.
apply :: proc(dir_fd: i32, cmd: tp.Command, allocator := context.allocator, opts := Options{}) -> (r: tp.Result) {
	sess, why := begin(dir_fd, true)
	if why != .None {r.reason = why;return}
	defer finish(&sess)
	st, lwhy := load(&sess, allocator)
	if lwhy != .None {r.reason = lwhy;return}
	defer tp.state_free(st)
	r = tp.apply(st, cmd)
	if r.reason != .None {return}
	if cwhy := commit(&sess, st, allocator, opts); cwhy != .None {
		r.reason = cwhy
		if cwhy != .Indeterminate {r.view = {}}
	}
	return
}

// Durable admission decision under the same fence as edits. A repeat of an
// already recorded request is confirmed only after renewed durability barriers.
admit :: proc(dir_fd: i32, bot: tp.MainBot_ID, target: tp.Topic_ID, key: tp.Key, request: tp.Request_ID, allocator := context.allocator, opts := Options{}) -> (r: tp.Admit_Result) {
	sess, why := begin(dir_fd, true)
	if why != .None {r.reason = why;return}
	defer finish(&sess)
	st, lwhy := load(&sess, allocator)
	if lwhy != .None {r.reason = lwhy;return}
	defer tp.state_free(st)
	r = tp.admit(st, bot, target, key, request)
	if r.reason != .None {return}
	if !r.fresh {
		if b := barrier(&sess); b != .None {r.reason = b}
		return
	}
	if cwhy := commit(&sess, st, allocator, opts); cwhy != .None {
		r.reason = cwhy
		r.fresh = false
	}
	return
}
