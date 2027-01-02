#+build darwin
package flowrun

// Shared native effect pool for durable hosts (runhost). The pool owns one
// stable Runner used only as backing storage for its two nonmoving Jobs;
// the standalone scheduler in run.odin is never driven through it. agent_job
// remains the sole adapter caller, with a fresh per-job authorization and
// the original grant, limits and scoped HOME/PATH. A durable coordinator
// begins an effect only after its own acknowledged Dispatch commit, joins
// the job before reading its outcome, and reads job_verified for evidence.

import "base:intrinsics"
import "core:c"
import "core:mem"

foreign import libc_pool "system:c"

@(private) SYSCTL_UUID_BYTES :: 64

@(default_calling_convention = "c")
foreign libc_pool {
	@(private, link_name = "sysctlbyname")
	c_sysctlbyname :: proc(name: cstring, oldp: rawptr, oldlenp: ^c.size_t, newp: rawptr, newlen: c.size_t) -> c.int ---
}

// Ignore SIGPIPE so a closed stdout reports write_failed instead of killing
// the process before its committed evidence can be handled.
native_ignore_sigpipe :: proc() {
	ignore := Sigaction{handler = SIG_IGN}
	_ = c_sigaction(SIGPIPE, &ignore, nil)
}

native_arm :: proc() -> bool {
	return host_arm(nil)
}

native_disarm :: proc() {
	host_disarm(nil)
}

native_signalled :: proc() -> bool {
	return host_cancelled(nil)
}

native_now_ms :: proc() -> u64 {
	return host_now_ms(nil)
}

native_wait_ms :: proc(ms: u64) {
	host_wait(nil, ms)
}

native_write :: proc(stream: Stream, data: string) -> bool {
	return host_write(nil, stream, data)
}

native_snapshot :: proc(path: string, a: mem.Allocator) -> Snapshot {
	return host_snapshot(nil, path, a)
}

// kern.bootsessionuuid as 16 raw bytes. False on any sysctl or parse failure;
// callers must fail closed rather than invent continuity.
native_boot_uuid :: proc() -> (uuid: [16]u8, ok: bool) {
	buf: [SYSCTL_UUID_BYTES]u8
	n := c.size_t(len(buf))
	if c_sysctlbyname("kern.bootsessionuuid", raw_data(buf[:]), &n, nil, 0) != 0 {
		return {}, false
	}
	if int(n) > len(buf) { return {}, false }
	return decode_boot_uuid(buf[:int(n)])
}

@(private)
decode_boot_uuid :: proc(buf: []u8) -> (uuid: [16]u8, ok: bool) {
	out := 0
	for c in buf {
		if c == '-' || c == 0 {
			continue
		}
		if out >= 32 {
			return {}, false
		}
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
			return {}, false
		}
		v := hex_digit(c)
		if out % 2 == 0 {
			uuid[out / 2] = u8(v << 4)
		} else {
			uuid[out / 2] |= u8(v)
		}
		out += 1
	}
	if out != 32 {
		return {}, false
	}
	return uuid, true
}

Effect_Pool :: struct {
	default_step_ms: u64, // configured before any jobs are published
	step_timeouts_ms: [MAX_STEPS]u64,
	rn:         ^Runner,
	rc:         Real_Ctx,
	a:          mem.Allocator,
	grant_copies: [MAX_CONCURRENCY]Grant,
	inputs:     [MAX_CONCURRENCY][MAX_JOINED_BYTES]u8,
	last_token: u64, // last token handed to a begin, never reused
	// Durable HTTP turn bindings, one per job slot (turns_darwin.odin).
	binds:      [MAX_CONCURRENCY]Turn_Bind,
}

// Allocate the stable backing Runner. now_fn/now_ctx optionally supply the
// shared clock (nil means the native monotonic clock). now_checked is the same
// clock reporting whether the read succeeded, for step workers; without it every
// now_fn reading counts.
effect_pool_create :: proc(
	pool: ^Effect_Pool, a: mem.Allocator, run_id: u64, start_ms: u64, budget_ms: u64,
	now_fn: proc(ctx: rawptr) -> u64 = nil, now_ctx: rawptr = nil,
	now_checked: proc(ctx: rawptr) -> (u64, bool) = nil,
) -> bool {
	if pool == nil || run_id == 0 || budget_ms < 1 || budget_ms > MAX_DEADLINE_MS {
		return false
	}
	rn, err := new(Runner, a)
	if err != nil {
		return false
	}
	pool^ = {}
	pool.rn = rn
	pool.a = a
	pool.rc = Real_Ctx{a = a, now_fn = now_fn, now_checked = now_checked, now_ctx = now_ctx}
	rn.host = Host {
		ctx       = &pool.rc,
		start     = host_start,
		join      = host_join,
		wait      = host_wait,
		now_ms    = pool_now,
		sample    = pool_sample,
		cancelled = host_cancelled,
	}
	rn.run_id = run_id
	rn.start_ms = start_ms
	rn.budget_ms = budget_ms
	return true
}

// Stop and join every live worker exactly once, then release the backing.
effect_pool_destroy :: proc(pool: ^Effect_Pool) {
	if pool == nil {
		return
	}
	if pool.rn != nil {
		effect_pool_drain(pool)
		mem.zero_explicit(pool.rn, size_of(Runner))
		free(pool.rn, pool.a)
	}
	pool^ = {}
}

// Begin one agent effect. The input is copied into stable pool storage
// before the worker starts; the caller's grant strings are borrowed only
// for the pool lifetime. False means no worker was created.
effect_pool_begin :: proc(pool: ^Effect_Pool, eff: Effect, grant: ^Grant) -> (^Job, bool) {
	return effect_pool_begin_monitored(pool, eff, grant, {})
}

// Begin one agent effect with a fresh job token and an optional Started sink.
// The sink emits once, at the first accepted driver callback, never at
// dispatch. A nil sink keeps the legacy behavior. The token is job_token(job)
// until the slot is joined.
effect_pool_begin_monitored :: proc(pool: ^Effect_Pool, eff: Effect, grant: ^Grant, sink: Start_Sink) -> (^Job, bool) {
	return effect_pool_begin_evidence(pool, eff, grant, sink, {})
}

// As effect_pool_begin_monitored, with an optional typed evidence sink that the
// adapter event stream feeds from the worker thread. A nil sink keeps the
// adapter's empty event sink.
effect_pool_begin_evidence :: proc(
	pool: ^Effect_Pool, eff: Effect, grant: ^Grant, sink: Start_Sink, evidence: Evidence_Sink, turn_ms: u64 = 0,
	steer: Codex_Steer = {}, watch_epoch: u64 = 0,
) -> (^Job, bool) {
	if pool == nil || pool.rn == nil || !grant_valid(grant) || pool.last_token == max(u64) {
		return nil, false
	}
	controlled := steer.observe != nil || steer.poll != nil || steer.result != nil || steer.ctx != nil
	if controlled && (steer.observe == nil || steer.poll == nil || steer.result == nil ||
	   grant.route != .Codex || grant.standalone.active || !grant.child_per_dispatch || !grant.effort_medium ||
	   sink.emit == nil || evidence.emit == nil) {
		return nil, false
	}
	if len(eff.input) > MAX_JOINED_BYTES {
		return nil, false
	}
	for k in 0 ..< len(pool.rn.jobs) {
		job := &pool.rn.jobs[k]
		if job.used {
			continue
		}
		copy(pool.inputs[k][:], eff.input)
		eff2 := eff
		eff2.input = string(pool.inputs[k][:len(eff.input)])
		// Per-slot grant copy: a later begin must never overwrite the
		// authority an earlier live worker is still reading.
		pool.grant_copies[k] = grant^
		job.grant = &pool.grant_copies[k]
		// A turn or command job may have used this slot before.
		job.command = {}
		job.command_failed = false
		job.turn = nil
		job.bind = nil
		job.owner = pool.rn
		job.used = true
		job.done = 0
		job.n = 0
		job.status = .Internal
		job.verified = false
		job.nonlaunch = false
		job.usage, job.watch_usage = {}, {}
		job.recovery = false
		job.eff = eff2
		job_reset_monitor(job, pool.last_token + 1, sink)
		job.evidence = evidence
		job.steer, job.watch_epoch = steer, watch_epoch
		job.turn_ms = turn_ms
		job.step_timeout_ms = pool.default_step_ms
		if eff.ticket.step < len(pool.step_timeouts_ms) && pool.step_timeouts_ms[eff.ticket.step] != 0 {
			job.step_timeout_ms = pool.step_timeouts_ms[eff.ticket.step]
		}
		if !host_start(&pool.rc, job) {
			job_retire_monitor(job)
			job.interruption, job.watch_epoch = {}, 0
			job.used = false
			job.verified = false
			job.grant = nil
			return nil, false
		}
		pool.last_token += 1
		return job, true
	}
	return nil, false
}

// The ready job with the lowest input item, or nil. Does not join or retire.
effect_pool_take_ready :: proc(pool: ^Effect_Pool) -> ^Job {
	if pool == nil || pool.rn == nil {
		return nil
	}
	best: ^Job
	for k in 0 ..< len(pool.rn.jobs) {
		j := &pool.rn.jobs[k]
		if !effect_job_ready(j) {
			continue
		}
		if best == nil || j.eff.ticket.item < best.eff.ticket.item {
			best = j
		}
	}
	return best
}

effect_pool_request_stop :: proc(pool: ^Effect_Pool) {
	if pool != nil && pool.rn != nil {
		signal_stop(pool.rn)
	}
}

// True once the permanent pool stop was requested. A per-job stop never sets it.
effect_pool_stopped :: proc(pool: ^Effect_Pool) -> bool {
	return pool != nil && pool.rn != nil && intrinsics.atomic_load_explicit(&pool.rn.stop, .Acquire) != 0
}

// Stop one attempt. The drain window runs first, then the cancel poll forces.
// A zero drain forces at once. The token must be the one the begin returned.
// The pool flag and every other job stay untouched.
effect_pool_stop_job :: proc(pool: ^Effect_Pool, job: ^Job, token, drain_ms: u64) -> Stop_Result {
	if pool == nil || pool.rn == nil || job == nil || job.owner != pool.rn {
		return .Bad_Request
	}
	return job_request_stop(job, token, pool_now(&pool.rc), drain_ms)
}

// Join one started job exactly once and retire its slot. The outcome fields
// remain readable after return until the slot is begun again. The token dies
// at the join, so a late callback or stop for it is stale.
effect_pool_join :: proc(pool: ^Effect_Pool, job: ^Job) {
	if pool == nil || job == nil || !job.used {
		return
	}
	host_join(&pool.rc, job)
	job_retire_monitor(job)
	job.used = false
}

// Revoke logically and join every live worker. Safe to call repeatedly.
effect_pool_drain :: proc(pool: ^Effect_Pool) {
	if pool == nil || pool.rn == nil {
		return
	}
	signal_stop(pool.rn)
	for k in 0 ..< len(pool.rn.jobs) {
		j := &pool.rn.jobs[k]
		if j.used {
			host_join(&pool.rc, j)
			job_retire_monitor(j)
			j.used = false
		}
		j.interruption, j.watch_epoch = {}, 0
		j.usage, j.watch_usage = {}, {}
	}
}

// The scheduler's owner may observe ready without retiring the token.
effect_job_ready :: proc(job: ^Job) -> bool {
	return job != nil && job.used && intrinsics.atomic_load_explicit(&job.done, .Acquire) == 1
}
