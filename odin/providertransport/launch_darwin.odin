#+build darwin
package providertransport

// Reservation and supervised launch of the private trust helper
// (docs/migration/noko-transport-launch.md). The session owner reserves before
// any timed dial. A supervised worker thread owns the blocking steps: image
// resolution, spawn, identity checks and the startup exchange. It lives in
// slot-owned storage, so it never touches a session after release. The owner
// only polls in slices of at most 20 ms with a full stop check, and any stop
// ends in one 100 ms monotonic drain of the exact child PID and the worker. A
// missed bound is latched and the slot keeps everything until a later
// supervise proves disposal. The slot is never recycled on a miss.

import "core:c"
import "core:sync"
import "core:thread"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

@(private)
LAUNCH_HOOKS :: ODIN_TEST || LAUNCH_ACCEPTANCE

@(private)
JOB_IDLE :: u32(0)
@(private)
JOB_STARTING :: u32(1)
@(private)
JOB_READY :: u32(2) // verified and acknowledged, waiting for its one claim
@(private)
JOB_CLAIMED :: u32(3) // the owner took the child and the channel
@(private)
JOB_ENDED :: u32(4) // failed, aborted or expired and drained or retained

// One launch. It lives in the slot, never in a session.
@(private)
Launch_Job :: struct {
	state:       u32, // atomic
	abort:       u32, // atomic, set by the owner on stop or release
	done:        u32, // atomic, set last by the worker
	sock:        c.int, // atomic, parent channel end, negative when absent
	detect_ns:   i64, // atomic, latched once, start of the shared drain budget
	gen:         u64,
	startup_end: i64,
	prepared_ns: i64,
	expire_ns:   i64, // atomic
	thread:     ^thread.Thread,
	seam:        Spawn_Proc, // package tests only
	seam_ctx:    rawptr,
	seam_exchange: bool, // package tests only, run the startup exchange too
	// Atomic, package tests only, and no reset clears them: a set flag holds the
	// worker at its barrier, or its guard until a claim or an abort.
	held:       [Barrier]u32,
	guard_hold: u32,
}

@(private)
launch_generation: u64 // checked and never reused

// Controlled barriers that model a blocked native call. They ignore abort on
// purpose, so the owner bound can be measured while the worker is stuck.
@(private)
Barrier :: enum u8 {
	Before_Spawn,
	After_Spawn,
}

when ODIN_TEST {
	@(private)
	PRE_SPAWN_ARMED :: u32(2)
	@(private)
	PRE_SPAWN_ENTERED :: u32(3)
}

@(private)
barrier :: proc(s: ^Trust_Slot, point: Barrier) {
	when LAUNCH_HOOKS {
		ms := sync.atomic_load(&s.barrier_ms[point])
		end := tick_ns() + ms * MS_TO_NS
		for ms > 0 && tick_ns() < end {
			_ = c_poll(nil, 0, 1)
		}
		when ODIN_TEST {
			if point == .Before_Spawn {
				// Acknowledge entry without restoring a hold the owner released.
				_, _ = sync.atomic_compare_exchange_strong(&s.job.held[point], PRE_SPAWN_ARMED, PRE_SPAWN_ENTERED)
			}
		}
		for sync.atomic_load(&s.job.held[point]) != 0 {
			_ = c_poll(nil, 0, 1)
		}
	}
}

// Takes the next generation. Zero means the counter is spent for good.
@(private)
generation_take :: proc(counter: ^u64) -> u64 {
	for {
		cur := sync.atomic_load(counter)
		if cur == max(u64) { return 0 }
		if _, won := sync.atomic_compare_exchange_strong(counter, cur, cur + 1); won { return cur + 1 }
	}
}

@(private)
launch_generation_next :: proc() -> u64 {
	return generation_take(&launch_generation)
}

// ---------------------------------------------------------------- ownership

@(private)
Reap :: enum u8 {
	Reaped,
	Live,
	Lost, // ECHILD or an ambiguous error, ownership is no longer provable
}

// One exact wait on a PID the slot owns, then the SIGKILL when asked. The
// signal goes out only after the same locked wait reported the child live.
// The caller holds the slot mutex.
@(private)
slot_reap_pid :: proc(s: ^Trust_Slot, pid: c.int, kill: bool) -> Reap {
	if pid <= 0 { return .Lost }
	status: c.int
	r := c_waitpid(pid, &status, WNOHANG)
	if r == pid { return .Reaped }
	if r < 0 { return .Live if c_errno_loc()^ == EINTR else .Lost }
	if kill {
		if s.timing.kill_ns == 0 { s.timing.kill_ns = tick_ns() }
		_ = c_kill(pid, SIGKILL) // an error is reconciled by the next exact wait
	}
	return .Live
}

// Kills and reaps one owned PID until end_ns. On a miss the supervisor takes
// the PID and the violation is latched. A lost PID poisons admission.
@(private)
slot_drain :: proc(s: ^Trust_Slot, pid: c.int, end_ns: i64) -> bool {
	for {
		sync.mutex_lock(&s.mu)
		r := slot_reap_pid(s, pid, true)
		switch r {
		case .Reaped:
			if s.live == pid { s.live = 0 }
			if s.timing.reap_ns == 0 { s.timing.reap_ns = tick_ns() }
		case .Lost:
			if s.live == pid { s.live = 0 }
			sync.atomic_store(&s.poisoned, 1)
			sync.atomic_store(&s.violation, 1)
		case .Live:
			if tick_ns() >= end_ns {
				if s.live == pid { s.live = 0 }
				s.retained = pid
				sync.atomic_store(&s.violation, 1)
			}
		}
		missed := r == .Live && s.retained == pid
		sync.mutex_unlock(&s.mu)
		switch {
		case r == .Reaped: return true
		case r == .Lost || missed: return false
		}
		_ = c_poll(nil, 0, 1)
	}
}

// ---------------------------------------------------------------- decisions
// Pure lifecycle decisions. The procedures below apply them under the slot
// mutex, and the Quint witnesses replay through these same procedures.

@(private)
Drain_Step :: enum u8 {
	Idle,   // no live child, nothing to wait for or signal
	Reaped,
	Poison, // ownership is unprovable
	Retain, // bound missed, the supervisor takes the PID
	Wait,
}

@(private)
Detect_Step :: enum u8 {
	Latch, // first detection, record it
	Keep,  // an earlier detection owns the drain budget
}

@(private)
detect_decide :: proc(current: i64) -> Detect_Step {
	return .Latch if current == 0 else .Keep
}

// The shorter of the reservation end and the prepared lifetime. Equality has expired.
@(private)
claim_expired :: proc(now_ns, expire_ns: i64) -> bool {
	return now_ns >= expire_ns
}

// reap is meaningful only for a nonzero pid.
@(private)
drain_decide :: proc(pid: c.int, reap: Reap, expired: bool) -> Drain_Step {
	if pid == 0 { return .Idle }
	switch reap {
	case .Reaped: return .Reaped
	case .Lost:   return .Poison
	case .Live:
	}
	return .Retain if expired else .Wait
}

@(private)
Claim_Step :: enum u8 {
	Idle,   // no job to release
	Claim,  // take the thread and channel, then reset the storage
	Refuse, // the worker still runs or an active owner holds the job
}

@(private)
claim_decide :: proc(idle, require_retained, retained, done: bool) -> Claim_Step {
	if idle { return .Idle }
	if require_retained && !retained { return .Refuse }
	return .Claim if done else .Refuse
}

@(private)
free_decide :: proc(retained, live: c.int, job_retained, poisoned, job_idle: bool) -> bool {
	return retained == 0 && live == 0 && !job_retained && !poisoned && job_idle
}

// ---------------------------------------------------------------- drain

// Drains whatever child the launch currently owns, if any. The PID is read,
// waited and signaled inside one critical section, so two drainers never wait
// the same PID twice.
@(private)
slot_drain_live :: proc(s: ^Trust_Slot, end_ns: i64) -> bool {
	for {
		sync.mutex_lock(&s.mu)
		pid := s.live
		reap := slot_reap_pid(s, pid, true) if pid != 0 else .Reaped
		step := drain_decide(pid, reap, tick_ns() >= end_ns)
		#partial switch step {
		case .Reaped:
			s.live = 0
			if s.timing.reap_ns == 0 { s.timing.reap_ns = tick_ns() }
		case .Poison:
			s.live = 0
			sync.atomic_store(&s.poisoned, 1)
			sync.atomic_store(&s.violation, 1)
		case .Retain:
			s.live = 0
			s.retained = pid
			sync.atomic_store(&s.violation, 1)
		}
		clean := s.retained == 0 && sync.atomic_load(&s.poisoned) == 0
		sync.mutex_unlock(&s.mu)
		switch step {
		case .Idle, .Reaped:  return clean
		case .Poison, .Retain: return false
		case .Wait:
		}
		_ = c_poll(nil, 0, 1)
	}
}

// ---------------------------------------------------------------- job storage

// Returns the job storage to idle. Atomic fields change only by atomic stores,
// so a concurrent load never races with a struct assignment. Caller holds s.mu.
@(private)
job_reset_locked :: proc(j: ^Launch_Job) {
	j.gen = 0
	j.startup_end = 0
	j.prepared_ns = 0
	sync.atomic_store(&j.expire_ns, 0)
	j.thread = nil
	j.seam = nil
	j.seam_ctx = nil
	j.seam_exchange = false
	sync.atomic_store(&j.abort, 0)
	sync.atomic_store(&j.done, 0)
	sync.atomic_store(&j.sock, -1)
	sync.atomic_store(&j.detect_ns, 0)
	sync.atomic_store(&j.state, JOB_IDLE)
}

// Takes exclusive ownership of a finished job. Exactly one caller receives the
// thread and channel. Caller holds s.mu.
@(private)
job_claim_locked :: proc(s: ^Trust_Slot, require_retained: bool) -> (th: ^thread.Thread, fd: c.int, step: Claim_Step) {
	j := &s.job
	fd = -1
	step = claim_decide(sync.atomic_load(&j.state) == JOB_IDLE, require_retained, s.job_retained, sync.atomic_load(&j.done) != 0)
	if step != .Claim { return }
	th = j.thread
	fd = sync.atomic_exchange(&j.sock, -1)
	job_reset_locked(j)
	s.job_retained = false
	return
}

// Joins and closes what a claim returned. Never called with s.mu held.
@(private)
job_dispose :: proc(th: ^thread.Thread, fd: c.int) {
	if th != nil {
		thread.join(th)
		thread.destroy(th)
	}
	if fd >= 0 { _ = c_close(fd) }
}

// Marks a non-idle job that its owner could not release in time.
@(private)
job_retain :: proc(s: ^Trust_Slot) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if sync.atomic_load(&s.job.state) != JOB_IDLE { s.job_retained = true }
}

// The owner and the worker may both detect a stop. The first one records the
// time and both drain under the budget counted from it.
@(private)
drain_detect :: proc(s: ^Trust_Slot, j: ^Launch_Job) -> i64 {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	d := sync.atomic_load(&j.detect_ns)
	if detect_decide(d) == .Latch {
		d = tick_ns()
		sync.atomic_store(&j.detect_ns, d)
		s.timing.detect_ns = d
	}
	return d
}

// Waits for the worker, joins it and returns the job storage to idle. False
// when the worker did not finish before end_ns.
@(private)
job_release :: proc(s: ^Trust_Slot, end_ns: i64) -> bool {
	j := &s.job
	if sync.atomic_load(&j.state) == JOB_IDLE { return true }
	for sync.atomic_load(&j.done) == 0 {
		if tick_ns() >= end_ns { return false }
		_ = c_poll(nil, 0, 1)
	}
	sync.mutex_lock(&s.mu)
	th, fd, step := job_claim_locked(s, false)
	sync.mutex_unlock(&s.mu)
	switch step {
	case .Idle:   return true
	case .Refuse: return false
	case .Claim:  job_dispose(th, fd)
	}
	return true
}

// Frees the admission only when nothing is outstanding.
@(private)
slot_try_free :: proc(s: ^Trust_Slot) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if !free_decide(s.retained, s.live, s.job_retained, sync.atomic_load(&s.poisoned) != 0, sync.atomic_load(&s.job.state) == JOB_IDLE) { return false }
	sync.atomic_store(&s.busy, 0)
	return true
}

// ---------------------------------------------------------------- worker

@(private)
aborted :: proc(j: ^Launch_Job) -> bool {
	return sync.atomic_load(&j.abort) != 0 || tick_ns() >= j.startup_end
}

@(private)
sock_xfer :: proc(j: ^Launch_Job, buf: []u8, send: bool) -> bool {
	fd := sync.atomic_load(&j.sock)
	done := 0
	for done < len(buf) {
		if aborted(j) { return false }
		rest := buf[done:] // done < len(buf) holds here, so rest is not empty
		want := uint(len(rest))
		n: int
		if send {
			n = c_send(fd, raw_data(rest), want, 0)
		} else {
			n = c_recv(fd, raw_data(rest), want, 0)
		}
		if n > 0 {
			done += n
			continue
		}
		if n == 0 { return false } // early exit or a closed channel
		e := c_errno_loc()^
		if e == EINTR { continue }
		if e != EAGAIN { return false }
		pfd := Pollfd{fd = fd, events = POLLOUT if send else POLLIN}
		_ = c_poll(&pfd, 1, 10)
	}
	return true
}

// Fresh challenge and exact acknowledgement on this pair. The nonce is random,
// the reply must echo it with the owned child PID and the held generation.
@(private)
startup_exchange :: proc(j: ^Launch_Job, pid: c.int) -> bool {
	nonce: [16]u8
	ln_random(&nonce[0], len(nonce))
	challenge := startup_frame(STARTUP_CHALLENGE, ln_getpid(), j.gen, nonce[:])
	if !sock_xfer(j, challenge[:], true) { return false }
	ack: [STARTUP_BYTES]u8
	if !sock_xfer(j, ack[:], false) { return false }
	peer, gen, echoed, ok := startup_parse(ack[:], STARTUP_ACK)
	return ok && peer == pid && gen == j.gen && echoed == nonce
}

// SIGCONT only while the slot still owns the exact live child.
@(private)
launch_resume :: proc(s: ^Trust_Slot, pid: c.int) -> bool {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if s.live != pid { return false }
	status: c.int
	r := c_waitpid(pid, &status, WNOHANG)
	if r == pid {
		s.live = 0 // consumed, never signal again
		return false
	}
	return r == 0 && c_kill(pid, SIGCONT) == 0
}

// Opens the channel, spawns suspended, verifies, resumes and acknowledges.
// True means the child is ready and owned by the slot as live.
@(private)
launch_start :: proc(s: ^Trust_Slot, j: ^Launch_Job) -> bool {
	sv: [2]c.int
	if c_socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) < 0 { return false }
	one: c.int = 1
	flags := c_fcntl(sv[0], F_GETFL, 0)
	good := flags >= 0 &&
		c_fcntl(sv[0], F_SETFL, flags | O_NONBLOCK) >= 0 &&
		c_fcntl(sv[0], F_SETFD, FD_CLOEXEC) >= 0 &&
		c_fcntl(sv[1], F_SETFD, FD_CLOEXEC) >= 0 &&
		c_setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, size_of(one)) >= 0 &&
		c_setsockopt(sv[1], SOL_SOCKET, SO_NOSIGPIPE, &one, size_of(one)) >= 0
	// One distinct source above descriptor 3 for the single dup action.
	source := c_fcntl(sv[1], F_DUPFD_CLOEXEC, 10) if good else -1
	_ = c_close(sv[1])
	sync.atomic_store(&j.sock, sv[0])
	if source < 0 { return false }
	defer if source >= 0 { _ = c_close(source) }
	if aborted(j) { return false }

	img := Image{fd = -1}
	use_seam := ODIN_TEST && j.seam != nil
	if !use_seam {
		if ODIN_TEST || !image_open(&img) { return false }
	}
	defer if !use_seam { image_close(&img) }

	barrier(s, .Before_Spawn)
	if aborted(j) { return false }
	pid: c.int
	spawned: bool
	if use_seam {
		pid, spawned = j.seam(j.seam_ctx, source, sv[0])
	} else {
		rc: c.int
		pid, rc = spawn_helper(&img, source)
		spawned = rc == 0
	}
	// The child end is the child's alone, so an early exit reads as EOF at once.
	_ = c_close(source)
	source = -1
	if !spawned || pid <= 0 { return false }
	// Every successful spawn goes into the slot at once, even a late one.
	sync.mutex_lock(&s.mu)
	s.timing.spawn_return_ns = tick_ns()
	s.live = pid
	sync.mutex_unlock(&s.mu)
	barrier(s, .After_Spawn)
	if aborted(j) { return false }

	if !use_seam {
		if !child_verified(&img, pid) || aborted(j) { return false }
		if !launch_resume(s, pid) { return false }
		if !startup_exchange(j, pid) { return false }
	} else if j.seam_exchange {
		if !startup_exchange(j, pid) { return false }
	}
	if aborted(j) { return false }
	j.prepared_ns = tick_ns()
	sync.atomic_store(&j.expire_ns, min(j.startup_end, j.prepared_ns + TRUST_PREPARED_TTL_NS))
	sync.atomic_store(&j.state, JOB_READY)
	return true
}

// While ready the worker expires an unused child by itself. Winning the state
// change decides between the owner's claim and the expiry.
@(private)
launch_guard :: proc(s: ^Trust_Slot, j: ^Launch_Job) {
	when ODIN_TEST {
		// Keeps the guard from expiring the child first, until a claim or an abort.
		for sync.atomic_load(&j.guard_hold) != 0 && sync.atomic_load(&j.state) == JOB_READY && sync.atomic_load(&j.abort) == 0 {
			_ = c_poll(nil, 0, 1)
		}
	}
	for sync.atomic_load(&j.state) != JOB_CLAIMED {
		if sync.atomic_load(&j.abort) != 0 || claim_expired(tick_ns(), sync.atomic_load(&j.expire_ns)) {
			if _, won := sync.atomic_compare_exchange_strong(&j.state, JOB_READY, JOB_ENDED); won {
				detect := drain_detect(s, j)
				invalidate_mark(s, j)
				_ = slot_drain_live(s, detect + TRUST_CLEANUP_NS)
			}
			return
		}
		_ = c_poll(nil, 0, 5)
	}
}

// Stops the channel without closing it, so no descriptor is reused while the
// worker may still use it.
@(private)
invalidate :: proc(j: ^Launch_Job) {
	if fd := sync.atomic_load(&j.sock); fd >= 0 { _ = c_shutdown(fd, SHUT_RDWR) }
}

// Invalidates and records the first time it did. Call after drain_detect.
@(private)
invalidate_mark :: proc(s: ^Trust_Slot, j: ^Launch_Job) {
	invalidate(j)
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	if s.timing.invalidate_ns == 0 { s.timing.invalidate_ns = tick_ns() }
}

// Every timing write holds the slot mutex that native_timing reads under.
@(private)
timing_mark :: proc(s: ^Trust_Slot, field: ^i64, value: i64) {
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	field^ = value
}

@(private)
launch_worker :: proc(s: ^Trust_Slot) {
	j := &s.job
	if launch_start(s, j) {
		launch_guard(s, j)
	} else {
		detect := drain_detect(s, j)
		invalidate_mark(s, j)
		_ = slot_drain_live(s, detect + TRUST_CLEANUP_NS) // a late spawn goes straight to drain
		sync.atomic_store(&j.state, JOB_ENDED)
	}
	timing_mark(s, &s.timing.worker_done_ns, tick_ns())
	sync.atomic_store(&j.done, 1)
}

// ---------------------------------------------------------------- owner

@(private)
SHUT_RDWR :: 2

@(private)
Reservation :: struct {
	active:      bool,
	real:        bool, // false for the package test launcher
	transferred: bool, // the child and the channel moved into the session
	gen:         u64,
	connect:     i64,
	request:     i64,
	idle:        i64,
	end_ns:      i64,
	seam_exchange: bool, // package tests only
}

// Drains an unclaimed or failed launch within one 100 ms budget counted from
// detection. False means a missed bound, retained ownership or a poisoned slot.
@(private)
launch_drain_abort :: proc(st: ^State) -> bool {
	n := &st.native
	s := n.slot
	j := &s.job
	detect := drain_detect(s, j)
	sync.atomic_store(&j.abort, 1)
	invalidate_mark(s, j)
	end := detect + TRUST_CLEANUP_NS

	ok := false
	for {
		if !slot_drain_live(s, end) { break }
		if sync.atomic_load(&j.done) != 0 {
			ok = job_release(s, end)
			break
		}
		if tick_ns() >= end { break }
		_ = c_poll(nil, 0, 1)
	}
	ok = ok && slot_try_free(s)
	timing_mark(s, &s.timing.return_ns, tick_ns())
	if !ok {
		job_retain(s)
		sync.atomic_store(&s.violation, 1)
		st.facts.cleanup_failed = true
	}
	n.reservation.active = false
	return ok
}

@(private)
op_status :: proc(op: Op) -> Reserve_Status {
	switch op {
	case .Ok:        return .Ok
	case .Timeout:   return .Timeout
	case .Cancelled: return .Cancelled
	case .Revoked:   return .Revoked
	case .Clock:     return .Clock
	case .Alloc:     return .Allocation
	case .Eof, .Failed:
	}
	return .Launch_Failed
}

// Starts the worker and polls it. Every wait is a slice of at most 20 ms
// followed by a full stop check. A stop ends in the shared drain.
@(private)
launch_reserve :: proc(st: ^State, end_ns: i64, gen: u64) -> Op {
	n := &st.native
	s := n.slot
	if ODIN_TEST == false {
		if sync.atomic_load(&entry_ran) == 0 || !privilege_plain() { return .Failed }
	}
	if sync.atomic_load(&s.poisoned) != 0 {
		_ = trust_slot_reap(s) // never admits, it disposes a job that finished late
		return .Failed
	}
	if sync.atomic_load(&s.busy) != 0 && !trust_slot_reap(s) { return .Failed }
	if _, won := sync.atomic_compare_exchange_strong(&s.busy, 0, 1); !won { return .Failed }

	j := &s.job
	sync.mutex_lock(&s.mu)
	s.timing = Launch_Timing{admit_ns = tick_ns()}
	job_reset_locked(j)
	j.gen = gen
	j.startup_end = end_ns
	j.seam = n.launch
	j.seam_ctx = n.launch_ctx
	j.seam_exchange = n.reservation.seam_exchange
	sync.atomic_store(&j.state, JOB_STARTING)
	sync.mutex_unlock(&s.mu)
	// lifetime: s and the seam context it holds outlive the worker. In production s is
	// trust_global_slot, in package tests the caller keeps both until disposal, and only
	// a claim that saw the worker done joins it and returns the job to idle.
	// The handle is published under the mutex that every claim of it takes.
	sync.mutex_lock(&s.mu)
	j.thread = thread.create_and_start_with_poly_data(s, launch_worker)
	if j.thread == nil {
		job_reset_locked(j)
		sync.mutex_unlock(&s.mu)
		sync.atomic_store(&s.busy, 0)
		return .Alloc
	}
	sync.mutex_unlock(&s.mu)

	for {
		if op := check(st); op != .Ok {
			_ = launch_drain_abort(st)
			return op
		}
		if sync.atomic_load(&j.state) == JOB_READY {
			if op := check(st); op != .Ok {
				_ = launch_drain_abort(st)
				return op
			}
			return .Ok
		}
		if sync.atomic_load(&j.done) != 0 {
			_ = launch_drain_abort(st)
			return .Failed
		}
		_ = c_poll(nil, 0, c.int(min(max(slice_ms(st), 1), 20)))
	}
}

// Exclusive transfer of the live reservation into the session. No spawn, no
// wait on the worker. A reservation that expired or was drained fails closed.
// Expiry is judged after the transfer is won, so a pause across the claim cannot
// pass an expired child. A refused child stays in the slot, and the drop of the
// untransferred reservation is its one teardown.
@(private)
launch_claim :: proc(st: ^State) -> Op {
	n := &st.native
	s := n.slot
	j := &s.job
	if _, won := sync.atomic_compare_exchange_strong(&j.state, JOB_READY, JOB_CLAIMED); !won { return .Failed }
	if claim_expired(tick_ns(), sync.atomic_load(&j.expire_ns)) {
		if op := check(st); op != .Ok { return op }
		return .Timeout
	}
	sync.mutex_lock(&s.mu)
	pid := s.live
	sync.mutex_unlock(&s.mu)
	fd := sync.atomic_exchange(&j.sock, -1)
	n.trust.fd = fd
	n.trust.pid = pid
	n.trust.state = .Prepared
	n.trust.prepared_ns = j.prepared_ns
	n.reservation.transferred = true
	if pid == 0 || fd < 0 { return .Failed } // teardown still owns and drains both
	return .Ok
}

// Checks the limits and the stop state, then reserves under the shortest end.
@(private)
native_reserve :: proc(st: ^State, l: http.Limits) -> Reserve_Status {
	n := &st.native
	if st.sess.stage != .Bound || st.sess.dials != 0 || n.reservation.active { return .Already_Reserved }
	end, end_ok := dial_end(st, l)
	if !end_ok {
		latch_policy(st)
		return .Invalid_Limits
	}
	st.phase_end = end
	st.op_end = 0
	if op := check(st); op != .Ok { return op_status(op) }
	gen := launch_generation_next()
	if gen == 0 { return .Exhausted }
	if op := launch_reserve(st, end, gen); op != .Ok { return op_status(op) }
	n.reservation = Reservation{
		active  = true,
		real    = true,
		gen     = gen,
		connect = i64(l.connect),
		request = i64(l.request),
		idle    = i64(l.idle),
		end_ns  = end,
	}
	return .Ok
}

// The dial claims. It never starts anything. Limits may only be tighter than
// the reserved ones.
@(private)
native_prepare :: proc(st: ^State, l: http.Limits) -> Op {
	n := &st.native
	if !n.reservation.active || n.reservation.transferred { return .Failed }
	if i64(l.connect) > n.reservation.connect || i64(l.request) > n.reservation.request || i64(l.idle) > n.reservation.idle { return .Failed }
	if tick_ns() >= n.reservation.end_ns { return .Timeout }
	return launch_claim(st)
}

// Releases an unused reservation. Claimed children belong to the exchange.
@(private)
reservation_drop :: proc(st: ^State) -> bool {
	n := &st.native
	if !n.reservation.active || n.reservation.transferred { return true }
	return launch_drain_abort(st)
}

@(private)
native_unreserve :: proc(st: ^State) -> bool {
	n := &st.native
	if !n.reservation.active || n.reservation.transferred { return false }
	return reservation_drop(st)
}

@(private)
native_supervise :: proc() -> bool {
	return trust_slot_reap(&trust_global_slot)
}

@(private)
native_host_entry :: proc() -> (bool, c.int) {
	return host_entry_darwin()
}

@(private)
native_timing :: proc() -> Launch_Timing {
	s := &trust_global_slot
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	return s.timing
}

// ---------------------------------------------------------------- acceptance

// One exchange of a claimed reservation with synthetic DER, through the same
// claim, framing, exchange and teardown as the TLS path. The build gate keeps
// it refused unless NOKO_LAUNCH_ACCEPTANCE is set.
@(private)
native_acceptance_exchange :: proc(st: ^State, der: []u8) -> (Trust_Verdict, Reserve_Status) {
	n := &st.native
	if !n.reservation.active || n.reservation.transferred || len(der) == 0 { return .Failed, .Invalid_State }
	l := http.Limits{connect = time.Duration(n.reservation.connect), request = time.Duration(n.reservation.request), idle = time.Duration(n.reservation.idle)}
	if op := native_prepare(st, l); op != .Ok { return .Failed, op_status(op) }
	id := Trust_Id{generation = n.reservation.gen, dest = st.dest, attempt = 1}
	chain := [1][]u8{der}
	req, made, alloc_failed := trust_request_make(id, chain[:], st.allocator)
	if alloc_failed { return .Failed, .Allocation }
	if !made { return .Failed, .Launch_Failed }
	defer trust_request_free(req, st.allocator)
	stop := Trust_Stop{ctx = st, probe = trust_probe, end_ns = effective_end(st)}
	verdict, op := trust_exchange(n.slot, &n.trust, id, req, stop)
	if !n.trust.cleanup_ok { st.facts.cleanup_failed = true }
	return verdict, op_status(op)
}

// SIGSTOP of the exact child the slot owns, to stall a real helper. Only the
// exact live PID under the slot mutex is signaled.
@(private)
native_acceptance_stop_child :: proc() -> bool {
	s := &trust_global_slot
	sync.mutex_lock(&s.mu)
	defer sync.mutex_unlock(&s.mu)
	pid := s.live
	status: c.int
	if pid == 0 || c_waitpid(pid, &status, WNOHANG) != 0 { return false }
	return c_kill(pid, SIGSTOP) == 0
}

@(private)
native_acceptance_barrier :: proc(after_spawn: bool, ms: i64) {
	when LAUNCH_HOOKS {
		sync.atomic_store(&trust_global_slot.barrier_ms[.After_Spawn if after_spawn else .Before_Spawn], ms)
	}
}
