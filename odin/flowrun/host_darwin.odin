#+build darwin
package flowrun

// The real hosts and `process_main`. macOS only, like the adapter's Claude
// path. libc is declared directly, as flowgraph and aicli do.
//
// Authority. The only call that can start a process is adapter.run_claude_step
// in agent_job. It runs on a joinable worker, one per live agent effect (at
// most two), only for a ticket the coordinator issued, and only with the
// caller's Grant. For every dispatch it issues one fresh adapter.Authorization
// bound to the decimal run ID, step ID, node ID and the ticket serial, route
// Claude_Code and permission Deny_All, and passes it once by pointer. The
// launcher, environment (HOME from the caller, PATH=/usr/bin:/bin) and tool
// policy (NoTools, no requested features, no system prompt) are fixed here;
// nothing comes from workflow data. This is not an OS sandbox.
//
// Signals. SIGINT, SIGTERM and SIGHUP handlers store one atomic flag, with no
// SA_RESTART. Workers and the coordinator only read it.

import "base:intrinsics"
import "core:c"
import "core:mem"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "../adapter"
import agent "../../vendor/miko/agent"

foreign import libc "system:c"

@(private) O_RDONLY   :: 0x0000
@(private) O_NONBLOCK :: 0x0004
@(private) O_NOCTTY   :: 0x20000
@(private) O_CLOEXEC  :: 0x01000000
@(private) S_IFMT     :: 0o170000
@(private) S_IFREG    :: 0o100000
@(private) SIGHUP     :: 1
@(private) SIGINT     :: 2
@(private) SIGPIPE    :: 13
@(private) SIGTERM    :: 15
@(private) SIG_DFL    :: uintptr(0)
@(private) SIG_IGN    :: uintptr(1)
@(private) POLLOUT    :: 0x0004
@(private) POLLERR    :: 0x0008
@(private) POLLHUP    :: 0x0010
@(private) POLLNVAL   :: 0x0020
@(private) O_NOFOLLOW :: 0x0100
@(private) MNT_LOCAL  :: 0x00001000
@(private) STATFS_BYTES :: 2176
@(private) CLOCK_MONOTONIC_RAW :: 4
@(private) STAT_BYTES :: 144 // Darwin 64-bit struct stat; st_mode is a u16 at offset 4
@(private) CHILD_PATH :: "/usr/bin:/bin"

@(private)
Sigaction :: struct {
	handler: uintptr,
	mask:    u32,
	flags:   c.int,
}

@(private)
Pollfd :: struct {
	fd:      c.int,
	events:  c.short,
	revents: c.short,
}

@(default_calling_convention = "c")
foreign libc {
	@(private, link_name = "__error")
	c_errno_loc :: proc() -> ^c.int ---
	@(private, link_name = "sigaction")
	c_sigaction :: proc(sig: c.int, act: ^Sigaction, old: ^Sigaction) -> c.int ---
	@(private, link_name = "poll")
	c_poll :: proc(fds: ^Pollfd, nfds: c.uint, timeout: c.int) -> c.int ---
	@(private, link_name = "open$NOCANCEL")
	c_open :: proc(path: cstring, flags: c.int) -> c.int ---
	@(private, link_name = "close")
	c_close :: proc(fd: c.int) -> c.int ---
	@(private, link_name = "read")
	c_read :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "write")
	c_write :: proc(fd: c.int, buf: rawptr, n: uint) -> int ---
	@(private, link_name = "usleep")
	c_usleep :: proc(us: c.uint) -> c.int ---
	@(private, link_name = "clock_gettime_nsec_np")
	c_clock_nsec :: proc(clock_id: c.int) -> u64 ---
}

when ODIN_ARCH == .arm64 {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat")
		c_fstat :: proc(fd: c.int, buf: rawptr) -> c.int ---
		@(private, link_name = "fstatfs")
		c_fstatfs :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
} else {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat$INODE64")
		c_fstat :: proc(fd: c.int, buf: rawptr) -> c.int ---
		@(private, link_name = "fstatfs$INODE64")
		c_fstatfs :: proc(fd: c.int, buf: rawptr) -> c.int ---
	}
}

// The one flag the handler writes. 0 = clear.
@(private)
g_signalled: u32

@(private)
on_signal :: proc "c" (sig: c.int) {
	intrinsics.atomic_store(&g_signalled, 1)
}

@(private)
signal_list :: proc "contextless" () -> [3]c.int {
	return [3]c.int{SIGINT, SIGTERM, SIGHUP}
}

@(private)
restore_defaults :: proc "contextless" () {
	dfl := Sigaction{handler = SIG_DFL}
	for sig in signal_list() {
		_ = c_sigaction(sig, &dfl, nil)
	}
}

@(private)
host_arm :: proc(ctx: rawptr) -> bool {
	intrinsics.atomic_store(&g_signalled, 0)
	act := Sigaction{handler = transmute(uintptr)on_signal}
	for sig in signal_list() {
		if c_sigaction(sig, &act, nil) != 0 {
			restore_defaults()
			return false
		}
	}
	return true
}

@(private)
host_disarm :: proc(ctx: rawptr) {
	restore_defaults()
}

@(private)
host_cancelled :: proc(ctx: rawptr) -> bool {
	return intrinsics.atomic_load(&g_signalled) != 0
}

@(private)
host_now_ms :: proc(ctx: rawptr) -> u64 {
	return c_clock_nsec(CLOCK_MONOTONIC_RAW) / 1_000_000
}

@(private)
host_wait :: proc(ctx: rawptr, ms: u64) {
	_ = c_usleep(c.uint(min(ms, 1000)) * 1000)
}

// One read of the file as flowgraph does: nonblocking, no controlling
// terminal, close-on-exec, regular files only, at most MAX_INPUT_BYTES + 1
// bytes, descriptor closed exactly once by defer.
@(private)
host_snapshot :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	return host_snapshot_impl(ctx, path, a, false)
}

@(private)
host_snapshot_impl :: proc(ctx: rawptr, path: string, a: mem.Allocator, strict: bool) -> Snapshot {
	if len(path) == 0 || len(path) > MAX_PATH_BYTES {
		return Snapshot{status = .Io}
	}
	for b in path {
		if b == 0 { return Snapshot{status = .Io} }
	}
	pbuf: [MAX_PATH_BYTES + 1]u8
	copy(pbuf[:], path)
	cpath := cstring(raw_data(pbuf[:]))

	fd: c.int
	for {
		flags: c.int = O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC
		if strict { flags |= O_NOFOLLOW }
		fd = c_open(cpath, flags)
		if fd >= 0 || c_errno_loc()^ != EINTR {
			break
		}
	}
	if fd < 0 {
		return Snapshot{status = .Io}
	}
	closed := false
	defer if !closed { c_close(fd) }

	st: [STAT_BYTES / 8]u64
	for {
		if c_fstat(fd, raw_data(st[:])) == 0 {
			break
		}
		if c_errno_loc()^ != EINTR {
			return Snapshot{status = .Io}
		}
	}
	if u32((st[0] >> 32) & 0xFFFF) & S_IFMT != S_IFREG {
		return Snapshot{status = .Io}
	}
	if strict {
		fs: [STATFS_BYTES / 8]u64
		for {
			if c_fstatfs(fd, raw_data(fs[:])) == 0 { break }
			if c_errno_loc()^ != EINTR { return Snapshot{status = .Io} }
		}
		if u32(fs[8] & 0xFFFFFFFF) & MNT_LOCAL == 0 { return Snapshot{status = .Io} }
	}

	buf, err := make([]u8, MAX_INPUT_BYTES + 1, a)
	if err != nil {
		return Snapshot{status = .Out_Of_Memory}
	}
	fdv := fd
	total, read_ok := read_fill(&fdv, fd_read, buf)
	if !read_ok {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
		return Snapshot{status = .Io}
	}
	if total > MAX_INPUT_BYTES {
		mem.zero_explicit(raw_data(buf), len(buf))
		delete(buf, a)
		return Snapshot{status = .Limit}
	}
	if strict {
		closed = true
		if c_close(fd) != 0 {
			mem.zero_explicit(raw_data(buf), len(buf))
			delete(buf, a)
			return Snapshot{status = .Io}
		}
	}
	return Snapshot{status = .Ok, bytes = buf[:total], backing = buf}
}

@(private)
fd_read :: proc(ctx: rawptr, dst: []u8) -> (int, int) {
	got := c_read((^c.int)(ctx)^, raw_data(dst), uint(len(dst)))
	if got < 0 {
		return -1, int(c_errno_loc()^)
	}
	return got, 0
}

@(private)
fd_write :: proc(ctx: rawptr, src: []u8) -> (int, int) {
	wrote := c_write((^c.int)(ctx)^, raw_data(src), uint(len(src)))
	if wrote < 0 {
		return -1, int(c_errno_loc()^)
	}
	return wrote, 0
}

@(private)
fd_pause :: proc(ctx: rawptr, max_ms: u64) -> bool {
	pfd := Pollfd{fd = (^c.int)(ctx)^, events = POLLOUT}
	// Capped before the narrowing, and never past the caller's remaining time.
	if c_poll(&pfd, 1, c.int(min(max_ms, 100))) < 0 {
		return c_errno_loc()^ == EINTR
	}
	return write_poll_ready(int(pfd.revents))
}

// A hung up or invalid sink fails, also when it reports that it is writable.
@(private)
write_poll_ready :: proc(revents: int) -> bool {
	return revents & (POLLERR | POLLHUP | POLLNVAL) == 0
}

// The library returns zero when it cannot read the clock.
@(private)
write_now :: proc(ctx: rawptr) -> (u64, bool) {
	ms := host_now_ms(ctx)
	return ms, ms != 0
}

// darwin_write over one descriptor the caller keeps open, with its idle bound.
// The caller ignores SIGPIPE.
darwin_write_fd :: proc(fd: i32, data: string, idle_ms: u64 = WRITE_IDLE_MS) -> bool {
	descriptor := c.int(fd)
	flags := Write_Flags{get = fd_get_flags, set = fd_set_flags}
	return write_nonblocking(flags, &descriptor, descriptor, fd_write, fd_pause, write_now, idle_ms, transmute([]u8)data)
}

// The status flags of one descriptor, injected so that a failed setup or
// restore is exercised without a broken descriptor.
@(private)
Write_Flags :: struct {
	ctx: rawptr,
	get: proc(ctx: rawptr, fd: c.int) -> (c.int, bool),
	set: proc(ctx: rawptr, fd: c.int, flags: c.int) -> bool,
	// Called just before the lock is taken, where a test observes a second
	// writer arriving; nil outside tests.
	entering: proc(ctx: rawptr),
}

// Status flags belong to the open file description, which duplicates share. One
// lock from the snapshot to the restore keeps a second writer from taking the
// temporary O_NONBLOCK for the original, or from restoring a blocking
// descriptor under a write in progress.
@(private)
g_write_flags_lock: sync.Mutex

// write_all_bytes with O_NONBLOCK set for the transfer: a write on a blocking
// descriptor would wait in the kernel, past the idle bound. The caller keeps the
// descriptor. A flag read, setup or restore that fails is a failed write; after
// a failed setup nothing is written.
@(private)
write_nonblocking :: proc(
	flags: Write_Flags, ctx: rawptr, fd: c.int, wr: Write_Fn, pause: Pause_Fn, now: Now_Fn, idle_ms: u64, data: []u8,
) -> bool {
	if len(data) == 0 {
		return true
	}
	if flags.entering != nil {
		flags.entering(flags.ctx)
	}
	sync.mutex_lock(&g_write_flags_lock)
	defer sync.mutex_unlock(&g_write_flags_lock)
	held, got := flags.get(flags.ctx, fd)
	if !got {
		return false
	}
	change := held & O_NONBLOCK == 0
	if change && !flags.set(flags.ctx, fd, held | O_NONBLOCK) {
		return false
	}
	written := write_all_bytes(ctx, wr, pause, now, idle_ms, data)
	if change && !flags.set(flags.ctx, fd, held) {
		return false
	}
	return written
}

@(private)
fd_get_flags :: proc(ctx: rawptr, fd: c.int) -> (c.int, bool) {
	for {
		held := posix.fcntl(posix.FD(fd), .GETFL)
		if held >= 0 {
			return held, true
		}
		if posix.errno() != .EINTR {
			return 0, false
		}
	}
}

@(private)
fd_set_flags :: proc(ctx: rawptr, fd: c.int, flags: c.int) -> bool {
	for {
		if posix.fcntl(posix.FD(fd), .SETFL, flags) >= 0 {
			return true
		}
		if posix.errno() != .EINTR {
			return false
		}
	}
}

// All bytes or false, as write_all_bytes, over standard output or error.
@(private)
host_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	return darwin_write_fd(2 if stream == .Err else 1, data)
}

// ---------------------------------------------------------------------------
// Agent workers
// ---------------------------------------------------------------------------

@(private)
Real_Ctx :: struct {
	a: mem.Allocator, // must be thread safe: at most two workers use it
	now_fn: proc(ctx: rawptr) -> u64, // nil = native clock; set by Effect_Pool
	// The same clock with its validity, for a caller whose clock can be lost.
	now_checked: proc(ctx: rawptr) -> (u64, bool),
	now_ctx: rawptr,
}

// Clock for a pool whose host context is its Real_Ctx: delegate to the
// caller-supplied clock when present so workers and coordinator share one
// timeline, otherwise use the native monotonic clock.
@(private)
pool_now :: proc(ctx: rawptr) -> u64 {
	rc := (^Real_Ctx)(ctx)
	if rc != nil && rc.now_fn != nil {
		return rc.now_fn(rc.now_ctx)
	}
	return host_now_ms(nil)
}

// pool_now with its validity. Zero from a checked clock is a time; zero from
// the native clock is a failed read.
@(private)
pool_sample :: proc(ctx: rawptr) -> (u64, bool) {
	rc := (^Real_Ctx)(ctx)
	if rc != nil && rc.now_checked != nil {
		return rc.now_checked(rc.now_ctx)
	}
	if rc != nil && rc.now_fn != nil {
		return rc.now_fn(rc.now_ctx), true
	}
	ms := host_now_ms(nil)
	return ms, ms != 0
}

@(private)
job_cancel_requested :: proc(ctx: rawptr) -> bool {
	job := (^Job)(ctx)
	return job_stop_requested(job) || host_cancelled(nil)
}

@(private)
decimal :: proc(buf: []u8, v: u64) -> string {
	i := len(buf)
	x := v
	for {
		i -= 1
		buf[i] = u8('0' + x % 10)
		x /= 10
		if x == 0 {
			break
		}
	}
	return string(buf[i:])
}

// Only reason None with full evidence and successful cleanup can publish text.
@(private)
map_outcome :: proc(o: ^adapter.Step_Outcome) -> Status {
	#partial switch o.reason {
	case .None:
		if o.evidence == adapter.ALL_EVIDENCE && !o.cleanup_failed {
			return .Ok
		}
	case .Cancelled:
		return .Cancelled
	case .Timed_Out:
		return .Timed_Out
	case .Out_Of_Memory:
		return .Out_Of_Memory
	}
	return .Failed
}

// The one production capture decision. It keeps the validated usage only for a
// fully evidenced, cleanly torn down, known, successful outcome whose ticket
// is the job's own. Every other case leaves the job without a snapshot. It
// holds no reference to the outcome and must run before the job is published.
usage_capture :: proc(job: ^Job, g: ^Grant, ticket: Ticket, o: ^adapter.Step_Outcome) {
	if job == nil {
		return
	}
	job.usage, job.watch_usage = {}, {}
	if g == nil || o == nil || ticket != job.eff.ticket || o.unknown_outcome {
		return
	}
	snapshot := Usage_Snapshot{valid = true, ticket = ticket, route = g.route, usage = o.usage}
	if job.scalars.turn_completed {job.watch_usage = snapshot}
	if map_outcome(o) == .Ok {job.usage = snapshot}
}

// One authorized dispatch. The sole caller of the adapter.
@(private)
agent_job :: proc(job: ^Job, a: mem.Allocator) {
	rn := job.owner
	g := job.grant
	if rn == nil || rn.host.now_ms == nil {
		job_complete(job, .Internal, nil)
		return
	}
	if job.turn != nil {
		// A typed HTTP turn owns no local Grant and settles itself.
		turn_job(job, a)
		return
	}
	if g == nil {
		g = rn.grant
	}
	if !grant_valid(g) {
		job_complete(job, .Internal, nil) // never launch without caller authority
		return
	}
	if job_stop_requested(job) || host_cancelled(nil) {
		job_complete(job, .Cancelled, nil)
		return
	}
	remaining, ok := runner_remaining(rn)
	if !ok {
		if job.step_timeout_ms != 0 {job.nonlaunch = true}
		job_complete(job, .Timed_Out, nil)
		return
	}
	cancel := agent.Cancel {
		ctx       = job,
		requested = job_cancel_requested,
	}
	if job.step_timeout_ms != 0 {remaining = min(remaining, job.step_timeout_ms)}
	if job.turn_ms != 0 {
		remaining = min(remaining, job.turn_ms)
	}
	outcome, launched := run_grant_step(job, g, job.eff, remaining, cancel, a)
	if !launched {
		job.nonlaunch = true // written before the Release publish in job_complete
		job_complete(job, .Failed, nil)
		return
	}

	status := map_outcome(&outcome)
	job.scalars = scalars_of(&outcome)
	usage_capture(job, g, job.eff.ticket, &outcome)
	if status == .Ok {
		job_complete(job, .Ok, bytes_of(outcome.result_text))
	} else {
		job_complete(job, status, nil)
	}
	adapter.free_step_outcome(&outcome, a)
}

// lifetime: the job's slot, its owner and everything the job borrows belong to
// the caller of host_start and outlive host_join, which joins this thread.
@(private)
worker_main :: proc(job: ^Job) {
	if job.command.run != nil {
		job.command.run(job.command.ctx, job)
		return
	}
	rc := (^Real_Ctx)(job.owner.host.ctx)
	agent_job(job, rc.a)
}

@(private)
host_start :: proc(ctx: rawptr, job: ^Job) -> bool {
	// A refused start owes no join. A standalone grant starts only its node.
	g := job.grant
	if g == nil && job.owner != nil {
		g = job.owner.grant
	}
	if g != nil && !standalone_effect_ok(g, job.eff) {
		return false
	}
	if job.turn != nil && !turn_effect_ok(job) {
		return false
	}
	// lifetime: job stays with the caller until host_join. The worker may finish
	// before the handle is stored; only this thread and the join read it.
	t := thread.create_and_start_with_poly_data(job, worker_main)
	if t == nil {
		return false
	}
	job.handle = t
	return true
}

@(private)
host_join :: proc(ctx: rawptr, job: ^Job) {
	if job.handle == nil {
		return
	}
	thread.destroy((^thread.Thread)(job.handle)) // joins first
	job.handle = nil
}

// ---------------------------------------------------------------------------
// Exported Darwin host surface for planhost/cli (planhost design.md
// "Composition and lifetime" 4 and 6). Caller-owned storage stays with
// the caller; these wrappers only adapt the private procs above.
// ---------------------------------------------------------------------------

darwin_snapshot_plain :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	return host_snapshot_impl(ctx, path, a, false)
}

darwin_snapshot_strict :: proc(ctx: rawptr, path: string, a: mem.Allocator) -> Snapshot {
	return host_snapshot_impl(ctx, path, a, true)
}

darwin_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	return host_write(ctx, stream, data)
}

darwin_arm :: proc(ctx: rawptr) -> bool { return host_arm(ctx) }

darwin_disarm :: proc(ctx: rawptr) { host_disarm(ctx) }

darwin_now_ms :: proc(ctx: rawptr) -> u64 { return host_now_ms(ctx) }

darwin_cancelled :: proc(ctx: rawptr) -> bool { return host_cancelled(ctx) }

// The transport deadline guard may poll this from its own thread.
darwin_signal_requested :: proc "contextless" () -> bool {return intrinsics.atomic_load(&g_signalled) != 0}

darwin_wait :: proc(ctx: rawptr, ms: u64) { host_wait(ctx, ms) }

// One authorized dispatch, decoupled from any concrete bridge: the
// caller supplies the job, the projected effect, the grant, the
// allocator and the completion callback. The prompt passed to the
// adapter is always effect.input (the projected slot input), never a
// second interpretation of the original job input.
Agent_Complete :: proc(ctx: rawptr, status: Status, data: []u8)

Agent_Rec :: struct {
	job:      ^Job,
	effect:   Effect,
	grant:    ^Grant,
	a:        mem.Allocator,
	complete: Agent_Complete,
	ctx:      rawptr,
	handle:   rawptr, // host-owned thread record while running
	persistent: bool,
	resume_id: string,
	event: adapter.Call_Vendor_Event,
}

@(private)
rec_complete :: proc(rec: ^Agent_Rec, status: Status, data: []u8) {
	if rec.complete != nil {
		rec.complete(rec.ctx, status, data)
		return
	}
	job_complete(rec.job, status, data)
}

// Run one authorized dispatch on the calling (worker) thread. Kept/destroyed
// thread bookkeeping lives in start_agent_worker/join_agent_worker; the
// outcome is published exactly once through rec_complete before cleanup.
agent_job_run :: proc(rec: ^Agent_Rec) {
	if rec == nil || rec.job == nil {
		if rec != nil && rec.complete != nil { rec.complete(rec.ctx, .Internal, nil) }
		return
	}
	job := rec.job
	g := rec.grant
	if !grant_valid(g) || job.owner == nil || job.owner.host.now_ms == nil {
		rec_complete(rec, .Internal, nil)
		return
	}
	if job_stop_requested(job) || host_cancelled(nil) {
		rec_complete(rec, .Cancelled, nil)
		return
	}
	remaining, ok := runner_remaining(job.owner)
	if !ok {
		rec_complete(rec, .Timed_Out, nil)
		return
	}
	cancel := agent.Cancel {
		ctx       = job,
		requested = job_cancel_requested,
	}
	outcome, launched := run_grant_step(job, g, rec.effect, remaining, cancel, rec.a, rec)
	if !launched {
		rec_complete(rec, .Failed, nil)
		return
	}
	status := map_outcome(&outcome)
	job.scalars = scalars_of(&outcome)
	usage_capture(job, g, rec.effect.ticket, &outcome)
	if status == .Ok {
		rec_complete(rec, .Ok, bytes_of(outcome.result_text))
	} else {
		rec_complete(rec, status, nil)
	}
	adapter.free_step_outcome(&outcome, rec.a)
}

// lifetime: the record and everything it borrows stay with the caller of
// start_agent_worker until join_agent_worker, which joins this thread.
@(private)
agent_worker_main :: proc(rec: ^Agent_Rec) {
	agent_job_run(rec)
}

// Begin rec on a fresh joinable worker thread. False means no worker
// exists and no join will follow.
start_agent_worker :: proc(rec: ^Agent_Rec) -> bool {
	if rec == nil { return false }
	// A refused start owes no join. A standalone grant starts only its node.
	if rec.grant != nil && !standalone_effect_ok(rec.grant, rec.effect) { return false }
	// lifetime: rec stays with the caller until join_agent_worker. The worker may
	// finish before the handle is stored; only this thread and the join read it.
	t := thread.create_and_start_with_poly_data(rec, agent_worker_main)
	if t == nil { return false }
	rec.handle = t
	return true
}

// Physically join and destroy rec's worker exactly once. No-op when no
// worker is running.
join_agent_worker :: proc(rec: ^Agent_Rec) {
	if rec == nil || rec.handle == nil { return }
	thread.destroy((^thread.Thread)(rec.handle)) // joins first
	rec.handle = nil
}

// `tail` is argv after `workflow run`.
process_main :: proc(tail: []string) -> int {
	ignore := Sigaction{handler = SIG_IGN}
	_ = c_sigaction(SIGPIPE, &ignore, nil)
	rc := Real_Ctx{a = context.allocator}
	host := Cli_Host {
		snapshot = host_snapshot,
		write    = host_write,
		arm      = host_arm,
		disarm   = host_disarm,
		run      = Host {
			ctx       = &rc,
			start     = host_start,
			join      = host_join,
			wait      = host_wait,
			now_ms    = host_now_ms,
			cancelled = host_cancelled,
		},
	}
	return execute(tail, host, context.allocator)
}
