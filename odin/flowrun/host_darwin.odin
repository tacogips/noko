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
import "core:thread"
import "../adapter"
import codexturn "../codexturn"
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
	}
} else {
	@(default_calling_convention = "c")
	foreign libc {
		@(private, link_name = "fstat$INODE64")
		c_fstat :: proc(fd: c.int, buf: rawptr) -> c.int ---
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
	if len(path) == 0 || len(path) > MAX_PATH_BYTES {
		return Snapshot{status = .Io}
	}
	pbuf: [MAX_PATH_BYTES + 1]u8
	copy(pbuf[:], path)
	cpath := cstring(raw_data(pbuf[:]))

	fd: c.int
	for {
		fd = c_open(cpath, O_RDONLY | O_NONBLOCK | O_NOCTTY | O_CLOEXEC)
		if fd >= 0 || c_errno_loc()^ != EINTR {
			break
		}
	}
	if fd < 0 {
		return Snapshot{status = .Io}
	}
	defer c_close(fd)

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

	buf, err := make([]u8, MAX_INPUT_BYTES + 1, a)
	if err != nil {
		return Snapshot{status = .Out_Of_Memory}
	}
	fdv := fd
	total, read_ok := read_fill(&fdv, fd_read, buf)
	if !read_ok {
		delete(buf, a)
		return Snapshot{status = .Io}
	}
	if total > MAX_INPUT_BYTES {
		delete(buf, a)
		return Snapshot{status = .Limit}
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
fd_pause :: proc(ctx: rawptr) {
	pfd := Pollfd{fd = (^c.int)(ctx)^, events = POLLOUT}
	_ = c_poll(&pfd, 1, 100)
}

// All bytes or false. Retries EINTR, polls on EAGAIN; EPIPE and the rest fail.
@(private)
host_write :: proc(ctx: rawptr, stream: Stream, data: string) -> bool {
	fd := c.int(1)
	if stream == .Err {
		fd = 2
	}
	return write_all_bytes(&fd, fd_write, fd_pause, transmute([]u8)data)
}

// ---------------------------------------------------------------------------
// Agent workers
// ---------------------------------------------------------------------------

@(private)
Real_Ctx :: struct {
	a: mem.Allocator, // must be thread safe: at most two workers use it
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

@(private)
cx_job_cancelled :: proc(ctx: rawptr) -> bool {
	return host_cancelled(nil)
}

@(private)
cx_job_revoked :: proc(ctx: rawptr) -> bool {
	job := (^Job)(ctx)
	return job_stop_requested(job)
}

// One authorized Codex dispatch through codexturn (one monitor, one turn).
@(private)
agent_job_codex :: proc(job: ^Job, a: mem.Allocator) {
	rn := job.owner
	if job_stop_requested(job) || host_cancelled(nil) {
		job.cx_code = .Cancelled
		job_complete(job, .Cancelled, nil)
		return
	}
	remaining, ok := runner_remaining(rn)
	if !ok {
		job.cx_code = .Timeout
		job_complete(job, .Timed_Out, nil)
		return
	}
	ticket := codexturn.workflow_ticket(
		rn.run_id,
		job.eff.ticket.serial,
		job.eff.ticket.step,
		plan_node_index(rn.plan, job.eff.ticket.step),
	)
	input := codexturn.Input {
		ticket       = ticket,
		prompt       = job.eff.input,
		mode         = .Text,
		result_cap   = codexturn.MAX_RESULT_BYTES_WORKFLOW,
		remaining_ms = remaining,
	}
	hooks := codexturn.Hooks{ctx = job, cancelled = cx_job_cancelled, revoked = cx_job_revoked, now_ms = host_now_ms}
	res := codexturn.run(rn.codex_profile^, input, hooks, a)
	job.cx_code = res.code
	if res.code == .None {
		job.usage = res.usage
		job.has_usage = true
		job_complete(job, .Ok, bytes_of(res.text))
	} else {
		status: Status = .Failed
		#partial switch res.code {
		case .Cancelled: status = .Cancelled
		case .Timeout: status = .Timed_Out
		case .Out_Of_Memory: status = .Out_Of_Memory
		}
		job_complete(job, status, nil)
	}
	codexturn.release(&res)
}

// One authorized dispatch. The sole caller of the adapter (Claude route).
@(private)
agent_job :: proc(job: ^Job, a: mem.Allocator) {
	rn := job.owner
	if rn.codex_profile != nil {
		agent_job_codex(job, a)
		return
	}
	g := rn.grant
	if g == nil {
		job.cx_code = .Internal
		job_complete(job, .Internal, nil) // never launch without caller authority
		return
	}
	if job_stop_requested(job) || host_cancelled(nil) {
		job_complete(job, .Cancelled, nil)
		return
	}
	remaining, ok := runner_remaining(rn)
	if !ok {
		job_complete(job, .Timed_Out, nil)
		return
	}
	idbuf: [20]u8
	identity := adapter.Step_Identity {
		workflow_execution_id = decimal(idbuf[:], rn.run_id),
		step_id               = job.eff.step_id,
		node_id               = job.eff.node_id,
		execution_index       = job.eff.ticket.serial,
	}
	auth := adapter.authorize(identity, .Claude_Code, .Deny_All)
	step := adapter.Step {
		identity   = identity,
		route      = .Claude_Code,
		permission = .Deny_All,
		model      = g.model,
		prompt     = job.eff.input,
		tools      = .NoTools,
	}
	env := [2]agent.Env_Entry{{"HOME", g.home}, {"PATH", CHILD_PATH}}
	launch := adapter.Launch {
		executable  = g.executable,
		working_dir = g.working_dir,
		env         = env[:],
	}
	limits := adapter.Limits {
		deadline_ms      = remaining,
		max_result_bytes = MAX_TEXT_BYTES,
		max_stream_bytes = 1_048_576,
		max_events       = 4096,
	}
	cancel := agent.Cancel {
		ctx       = job,
		requested = job_cancel_requested,
	}
	outcome := adapter.run_claude_step(step, &auth, launch, limits, {}, cancel, a)

	status := map_outcome(&outcome)
	if status == .Ok {
		// Copied final-turn usage alongside the job (adapter copies it
		// only on reason None); the coordinator seals it on acceptance.
		job.usage = outcome.usage
		job.has_usage = true
		job_complete(job, .Ok, bytes_of(outcome.result_text))
	} else {
		job_complete(job, status, nil)
	}
	adapter.free_step_outcome(&outcome, a)
}

@(private)
worker_main :: proc(t: ^thread.Thread) {
	job := (^Job)(t.data)
	rc := (^Real_Ctx)(job.owner.host.ctx)
	agent_job(job, rc.a)
}

@(private)
host_start :: proc(ctx: rawptr, job: ^Job) -> bool {
	t := thread.create(worker_main)
	if t == nil {
		return false
	}
	t.data = job
	job.handle = t
	thread.start(t)
	return true
}

@(private)
host_join :: proc(ctx: rawptr, job: ^Job) {
	if job.handle == nil {
		return
	}
	t := (^thread.Thread)(job.handle)
	thread.join(t)
	thread.destroy(t)
	job.handle = nil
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
