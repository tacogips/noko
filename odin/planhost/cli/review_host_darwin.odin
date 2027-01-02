#+build darwin
package cli

import "base:intrinsics"
import "core:c"
import "core:mem"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import fr "../../flowrun"
import local "../../flowplan/local"

foreign import review_libc "system:c"

@(private)
foreign review_libc {
	@(link_name = "flock")
	review_flock :: proc "c" (fd: c.int, operation: c.int) -> c.int ---
}

@(private) REVIEW_LOCK_EX :: 2
@(private) REVIEW_LOCK_NB :: 4

// The serial driver borrows a nonmoving host, its workspace path through
// close, and each immutable job through join. The allocator is used by the worker.
Review_Host :: struct {
	fd:            posix.FD,
	opened:        bool,
	working_dir:   string,
	device, inode: u64,
	allocator:     mem.Allocator,
	worker:        ^thread.Thread,
	job:           ^local.Review_Job,
	stopped:       u32,
	result:        local.Review_Completion,
}

// The native signal hooks are process-wide. Concurrent leases share the
// current signal scope, and the first lease of a fresh invocation clears it.
@(private) review_signal_mutex: sync.Mutex
@(private) review_signal_users: int

@(private)
review_host_signal_acquire :: proc() -> bool {
	sync.mutex_lock(&review_signal_mutex)
	defer sync.mutex_unlock(&review_signal_mutex)
	if review_signal_users == 0 && !fr.native_arm() {
		return false
	}
	review_signal_users += 1
	return true
}

@(private)
review_host_signal_release :: proc() {
	sync.mutex_lock(&review_signal_mutex)
	defer sync.mutex_unlock(&review_signal_mutex)
	review_signal_users -= 1
	if review_signal_users == 0 {
		fr.native_disarm()
	}
}

@(private)
review_host_canonical :: proc(path: cstring, expected: string) -> bool {
	canonical: [posix.PATH_MAX]u8
	resolved := posix.realpath(path, raw_data(canonical[:]))
	return resolved != nil && string(resolved) == expected
}

@(private)
review_host_private_dir :: proc(st: ^posix.stat_t) -> bool {
	return st.st_uid == posix.geteuid() &&
	       transmute(posix._mode_t)st.st_mode == 0o040700
}

review_host_open :: proc(h: ^Review_Host, grant: fr.Grant, a: mem.Allocator) -> bool {
	g := grant
	if h == nil || h.opened || a.procedure == nil || !fr.grant_valid(&g) {
		return false
	}
	path: [fr.MAX_WORKDIR_BYTES + 1]u8
	copy(path[:], grant.working_dir)
	cwd := cstring(raw_data(path[:]))
	if !review_host_canonical(cwd, grant.working_dir) {
		return false
	}
	fd := posix.open(cwd, {.DIRECTORY, .CLOEXEC, .NOFOLLOW})
	if fd < 0 {
		return false
	}
	lease := Review_Host{fd = posix.FD(fd), opened = true, working_dir = grant.working_dir, allocator = a}
	defer if !h.opened {
		posix.close(lease.fd)
	}
	st: posix.stat_t
	if posix.fstat(lease.fd, &st) != .OK || !review_host_private_dir(&st) ||
	   review_flock(c.int(fd), REVIEW_LOCK_EX | REVIEW_LOCK_NB) != 0 {
		return false
	}
	lease.device, lease.inode = u64(u32(st.st_dev)), u64(st.st_ino)
	if !review_host_lease(&lease, grant, lease.device, lease.inode) || !review_host_signal_acquire() {
		return false
	}
	h^ = lease
	return true
}

@(private)
review_host_lease :: proc(ctx: rawptr, grant: fr.Grant, device, inode: u64) -> bool {
	h := (^Review_Host)(ctx)
	if h == nil || !h.opened || grant.working_dir != h.working_dir ||
	   device != h.device || inode != h.inode {
		return false
	}
	path: [fr.MAX_WORKDIR_BYTES + 1]u8
	copy(path[:], grant.working_dir)
	cwd := cstring(raw_data(path[:]))
	if !review_host_canonical(cwd, grant.working_dir) {
		return false
	}
	d, i, ok := review_work_identity(cwd)
	st: posix.stat_t
	return ok && d == device && i == inode &&
	       posix.fstat(h.fd, &st) == .OK && review_host_private_dir(&st) &&
	       u64(u32(st.st_dev)) == device && u64(st.st_ino) == inode
}

@(private)
review_host_boundary :: proc(ctx: rawptr) -> fr.Status {
	h := (^Review_Host)(ctx)
	if intrinsics.atomic_load_explicit(&h.stopped, .Acquire) != 0 || fr.native_signalled() {
		return .Cancelled
	}
	if fr.native_now_ms() >= h.job.deadline_ms {
		return .Timed_Out
	}
	if !review_host_lease(h, h.job.grant, h.job.id.device, h.job.id.inode) {
		return .Failed
	}
	return .Ok
}

@(private)
review_host_worker :: proc(t: ^thread.Thread) {
	h := (^Review_Host)(t.data)
	job := h.job
	reply := review_controller(job.grant, job.id, job.input, review_host_boundary, h, h.allocator)
	h.result = local.Review_Completion{
		id = job.id, status = reply.status, verdict = reply.verdict, n = reply.n, bytes = reply.bytes,
	}
}

@(private)
review_host_start :: proc(ctx: rawptr, job: ^local.Review_Job) -> bool {
	h := (^Review_Host)(ctx)
	if h == nil || job == nil || !h.opened || h.worker != nil {
		return false
	}
	g := job.grant
	if !fr.grant_valid(&g) {
		return false
	}
	h.job = job
	intrinsics.atomic_store_explicit(&h.stopped, 0, .Release)
	if review_host_boundary(h) != .Ok {
		h.job = nil
		return false
	}
	t := thread.create(review_host_worker)
	if t == nil {
		h.job = nil
		return false
	}
	t.data = h
	h.worker = t
	thread.start(t)
	return true
}

@(private)
review_host_poll :: proc(ctx: rawptr, job: ^local.Review_Job) -> bool {
	h := (^Review_Host)(ctx)
	return h != nil && h.worker != nil && h.job == job && thread.is_done(h.worker)
}

@(private)
review_host_stop :: proc(ctx: rawptr, job: ^local.Review_Job) {
	h := (^Review_Host)(ctx)
	if h != nil && h.worker != nil && h.job == job {
		intrinsics.atomic_store_explicit(&h.stopped, 1, .Release)
	}
}

@(private)
review_host_join :: proc(ctx: rawptr, job: ^local.Review_Job) -> local.Review_Completion {
	h := (^Review_Host)(ctx)
	if h == nil || h.worker == nil || h.job != job {
		return local.Review_Completion{status = .Failed}
	}
	thread.join(h.worker)
	thread.destroy(h.worker)
	result := h.result
	if status := review_host_boundary(h); status != .Ok {
		result = local.Review_Completion{id = job.id, status = status}
	}
	h.worker = nil
	h.job = nil
	h.result = {}
	return result
}

@(private)
review_host_now :: proc(ctx: rawptr) -> u64 { return fr.native_now_ms() }

@(private)
review_host_cancelled :: proc(ctx: rawptr) -> bool { return fr.native_signalled() }

@(private)
review_host_wait :: proc(ctx: rawptr, ms: u64) { fr.native_wait_ms(min(ms, 20)) }

review_host_driver :: proc(h: ^Review_Host) -> local.Review_Driver {
	return local.Review_Driver{
		ctx = h, device = h.device, inode = h.inode,
		now_ms = review_host_now, cancelled = review_host_cancelled, lease = review_host_lease,
		start = review_host_start, poll = review_host_poll, stop = review_host_stop,
		join = review_host_join, wait = review_host_wait,
	}
}

review_host_close :: proc(h: ^Review_Host) {
	if h == nil || !h.opened {
		return
	}
	if h.worker != nil {
		review_host_stop(h, h.job)
		_ = review_host_join(h, h.job)
	}
	posix.close(h.fd)
	review_host_signal_release()
	h^ = {}
}
