#+build darwin
package providertransport

// Owner side of the private trust child (docs/migration/noko-transport-trust.md).
// The OS evaluation may block without bound, so it runs in a single use child
// over a fresh Unix socketpair. The owner only polls in slices of at most 20 ms
// and tears the child down with SIGKILL and an exact PID reap within a separate
// 100 ms budget. A child that cannot be reaped keeps its slot and PID in the
// slot until a later reap succeeds. The slot is never silently recycled.
//
// How the child image is started lives in launch_darwin.odin. The slot owns
// the launch worker and the exact PID of the child. trust_prepare below starts
// a child through a caller supplied launcher and exists for offline tests of
// this supervisor only. The dial path never calls it.

import "core:c"
import "core:sync"

foreign import supc "system:c"

@(private)
AF_UNIX :: 1
@(private)
SIGKILL :: 9
@(private)
WNOHANG :: 1
@(private)
SHUT_WR :: 1
@(private)
ECHILD :: 10

TRUST_CLEANUP_NS :: 100 * MS_TO_NS // kill to reap budget
TRUST_PREPARED_TTL_NS :: 5 * SECOND_NS // an unused reservation expires

@(default_calling_convention = "c")
foreign supc {
	@(private, link_name = "socketpair")
	c_socketpair :: proc(domain, kind, protocol: c.int, sv: ^[2]c.int) -> c.int ---
	@(private, link_name = "shutdown")
	c_shutdown :: proc(fd: c.int, how: c.int) -> c.int ---
	@(private, link_name = "kill")
	c_kill :: proc(pid: c.int, sig: c.int) -> c.int ---
	@(private, link_name = "waitpid")
	c_waitpid :: proc(pid: c.int, status: ^c.int, options: c.int) -> c.int ---
}

// Starts a child that owns child_fd and nothing else, and closes parent_fd.
// The launcher returns the PID of a child it owns. The caller closes child_fd.
Spawn_Proc :: #type proc(ctx: rawptr, child_fd, parent_fd: c.int) -> (pid: c.int, ok: bool)

// One slot admits one child at a time. Saturation refuses, nothing queues.
Trust_Slot :: struct {
	busy:      u32,
	mu:        sync.Mutex, // serializes signal and reap per PID
	progress:  sync.Futex, // stable across job resets
	retained:  c.int, // PID kept after a failed teardown
	live:      c.int, // PID of the launched child while the launch owns it
	signaled:  c.int, // under mu, exact owned PID after successful SIGKILL, including retention
	poisoned:  u32, // ownership became unprovable, admission is closed for good
	violation: u32, // a drain bound was missed
	job:       Launch_Job,
	job_retained: bool, // under mu, an owner missed its bound and left the job
	owner_finishing: bool, // under mu, disposal owns the slot through finalization
	timing:   Launch_Timing,
	barrier_ms: [Barrier]i64, // offline acceptance and package tests only
	probe: proc(s: ^Trust_Slot, point: Launch_Probe), // package tests only
	probe_ctx: rawptr, // borrowed until the worker is joined, package tests only
	reaps, job_claims, kill_calls: int, // package tests only, under mu
}

@(private)
trust_global_slot: Trust_Slot

Child_State :: enum u8 {
	Empty,
	Prepared,
	Claimed,
	Done,
}

Trust_Child :: struct {
	state:       Child_State,
	fd:          c.int,
	pid:         c.int,
	prepared_ns: i64,
	cleanup_ns:  i64, // last teardown duration
	cleanup_ok:  bool,
}

// Probe returns Ok or the first stop. end_ns is the absolute monotonic end of
// the wait including the turn cap. A tie expires.
Trust_Stop :: struct {
	ctx:    rawptr,
	probe:  proc(ctx: rawptr) -> Op,
	end_ns: i64,
}

trust_child_init :: proc(ch: ^Trust_Child) {
	ch^ = Trust_Child{fd = -1, cleanup_ok = true}
}

// Continues supervision of what an earlier failed teardown or abandoned launch
// left behind: the retained child and a worker that has not finished. True when
// the slot is free again. Safe to call at any time. It waits only to join a
// worker that has already finished. A lost PID (ECHILD or an ambiguous error)
// is never counted as reaped and never touched again. It poisons the slot, so
// admission stays closed, and a job its owner gave up on is still disposed of.
trust_slot_reap :: proc(s: ^Trust_Slot) -> bool {
	sync.mutex_lock(&s.mu)
	if s.owner_finishing {
		sync.mutex_unlock(&s.mu)
		return false
	}
	if sync.atomic_load(&s.busy) == 0 {
		sync.mutex_unlock(&s.mu)
		return true
	}
	lost := sync.atomic_load(&s.poisoned) != 0
	had_retained := false
	if !lost && s.retained != 0 {
		had_retained = true
		// The supervisor never expires a retained PID, it waits for the reap.
		switch drain_decide(s.retained, slot_reap_pid(s, s.retained, true), false) {
		case .Reaped:
			s.retained = 0
			slot_notify(s)
		case .Poison:
			s.retained = 0
			sync.atomic_store(&s.poisoned, 1)
			sync.atomic_store(&s.violation, 1)
			slot_notify(s)
			lost = true
		case .Idle, .Retain, .Wait:
			sync.mutex_unlock(&s.mu)
			return false
		}
	}
	// Only a job its owner gave up on is released here, claimed in this same
	// critical section so a newer admission can never be taken. A running worker
	// and a live owner's job are refused and stay where they are.
	if lost || s.job_retained {
		th, fd, step := job_claim_locked(s, true)
		if step == .Claim {
			s.owner_finishing = true
			sync.mutex_unlock(&s.mu)
			job_dispose(th, fd)
			sync.mutex_lock(&s.mu)
			s.owner_finishing = false
		}
		free := !lost && step != .Refuse && slot_free_locked(s)
		sync.mutex_unlock(&s.mu)
		return free
	}
	owns_job := sync.atomic_load(&s.job.state) != JOB_IDLE
	// Without a retained PID or an abandoned launch a live owner holds the slot.
	free := had_retained && !owns_job && slot_free_locked(s)
	sync.mutex_unlock(&s.mu)
	return free
}

// Reserves the slot and starts the child before any timed session work.
@(private)
trust_prepare :: proc(s: ^Trust_Slot, ch: ^Trust_Child, launch: Spawn_Proc, lctx: rawptr) -> Op {
	if launch == nil || ch.state != .Empty || sync.atomic_load(&s.poisoned) != 0 { return .Failed }
	if _, ok := sync.atomic_compare_exchange_strong(&s.busy, 0, 1); !ok { return .Failed }
	sync.mutex_lock(&s.mu)
	s.timing = Launch_Timing{admit_ns = tick_ns()}
	s.signaled = 0
	sync.mutex_unlock(&s.mu)
	sv: [2]c.int
	if c_socketpair(AF_UNIX, SOCK_STREAM, 0, &sv) < 0 {
		sync.atomic_store(&s.busy, 0)
		return .Failed
	}
	one: c.int = 1
	flags := c_fcntl(sv[0], F_GETFL, 0)
	ok := flags >= 0 &&
		c_fcntl(sv[0], F_SETFL, flags | O_NONBLOCK) >= 0 &&
		c_fcntl(sv[0], F_SETFD, FD_CLOEXEC) >= 0 &&
		c_fcntl(sv[1], F_SETFD, 0) >= 0 &&
		c_setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &one, size_of(one)) >= 0
	pid: c.int
	if ok { pid, ok = launch(lctx, sv[1], sv[0]) }
	_ = c_close(sv[1]) // the parent never keeps the child end
	if !ok || pid <= 0 {
		_ = c_close(sv[0])
		sync.atomic_store(&s.busy, 0)
		return .Failed
	}
	ch.fd = sv[0]
	ch.pid = pid
	ch.state = .Prepared
	ch.prepared_ns = tick_ns()
	return .Ok
}

// Closes the owned end once, kills the owned child and reaps it by exact PID
// within the cleanup budget. On a miss the PID and slot move to the slot and
// stay reserved. Idempotent.
@(private)
trust_teardown :: proc(s: ^Trust_Slot, ch: ^Trust_Child) -> bool {
	if ch.state == .Empty { return true }
	if ch.state == .Done { return ch.cleanup_ok }
	began := tick_ns()
	sync.mutex_lock(&s.mu)
	s.owner_finishing = true
	s.timing.detect_ns = began // the stop that ends an exchange is detected here
	sync.mutex_unlock(&s.mu)
	if ch.fd >= 0 {
		fd := ch.fd
		ch.fd = -1
		_ = c_close(fd)
	}
	timing_mark(s, &s.timing.invalidate_ns, tick_ns())
	ok := true
	if ch.pid != 0 {
		// The exact PID is signaled and waited only under the slot mutex. A miss
		// moves the PID to the slot, a lost PID poisons it, and neither frees it.
		pid := ch.pid
		ch.pid = 0
		launch_probe(s, .Teardown_Drain)
		ok = slot_drain(s, pid, began + TRUST_CLEANUP_NS)
	}
	// A claimed launch also needs its worker gone before the slot is reusable.
	if ok { ok = job_release(s, began + TRUST_CLEANUP_NS) }
	finished, returned := owner_finish(s, ok, began + TRUST_CLEANUP_NS)
	ch.cleanup_ns = returned - began
	ch.cleanup_ok = finished
	ch.state = .Done
	return ch.cleanup_ok
}

@(private)
trust_wait :: proc(fd: c.int, events: c.short, stop: Trust_Stop) {
	now := tick_ns()
	ms := wait_slice(now, stop.end_ns) / MS_TO_NS
	pfd := Pollfd{fd = fd, events = events}
	if fd < 0 {
		_ = c_poll(nil, 0, c.int(ms))
	} else {
		_ = c_poll(&pfd, 1, c.int(ms))
	}
}

// Runs the one exchange of a prepared child. The request is already framed for
// id. The result is trusted only when the child answered exactly once for the
// same identity, closed the pair and exited cleanly, and a fresh probe still
// passes. Teardown always runs before this returns, including on success.
@(private)
trust_exchange :: proc(s: ^Trust_Slot, ch: ^Trust_Child, id: Trust_Id, req: []u8, stop: Trust_Stop) -> (v: Trust_Verdict, op: Op) {
	defer trust_teardown(s, ch)
	if ch.state != .Prepared || len(req) == 0 { return .Failed, .Failed }
	ch.state = .Claimed
	if tick_ns() - ch.prepared_ns >= TRUST_PREPARED_TTL_NS { return .Failed, .Failed }

	Phase :: enum u8 {Send, Reply, Exit}
	phase := Phase.Send
	sent, got := 0, 0
	reply: [TRUST_REPLY_BYTES + 1]u8
	for {
		if op = stop.probe(stop.ctx); op != .Ok { return .Failed, op }
		if tick_ns() >= stop.end_ns { return .Failed, .Timeout }
		switch phase {
		case .Send:
			n := c_send(ch.fd, raw_data(req[sent:]), uint(len(req[sent:])), 0)
			if n > 0 {
				sent += n
				if sent == len(req) {
					if c_shutdown(ch.fd, SHUT_WR) < 0 { return .Failed, .Failed }
					phase = .Reply
				}
			} else {
				e := c_errno_loc()^
				if n == 0 || (e != EAGAIN && e != EINTR) { return .Failed, .Failed }
				if e == EAGAIN { trust_wait(ch.fd, POLLOUT, stop) }
			}
		case .Reply:
			n := c_recv(ch.fd, raw_data(reply[got:]), uint(len(reply) - got), 0)
			if n > 0 {
				got += n
				if got > TRUST_REPLY_BYTES { return .Failed, .Failed } // extra data
			} else if n == 0 {
				if got != TRUST_REPLY_BYTES { return .Failed, .Failed }
				phase = .Exit
			} else {
				e := c_errno_loc()^
				if e != EAGAIN && e != EINTR { return .Failed, .Failed }
				if e == EAGAIN { trust_wait(ch.fd, POLLIN, stop) }
			}
		case .Exit:
			status: c.int
			sync.mutex_lock(&s.mu) // the exit wait is serialized with every signal
			r := c_waitpid(ch.pid, &status, WNOHANG)
			werr := c_errno_loc()^
			if r == ch.pid {
				if s.live == ch.pid { s.live = 0 }
				// This exact wait precedes the teardown interval.
				slot_record_reap(s, draining = false)
				slot_notify(s)
			}
			sync.mutex_unlock(&s.mu)
			if r == ch.pid {
				ch.pid = 0
				if status != 0 { return .Failed, .Failed } // crash, signal or nonzero exit
				if op = stop.probe(stop.ctx); op != .Ok { return .Failed, op }
				if tick_ns() >= stop.end_ns { return .Failed, .Timeout }
				verdict, ok := trust_reply_decode(reply[:TRUST_REPLY_BYTES], id)
				if !ok { return .Failed, .Failed }
				return verdict, .Ok
			}
			if r < 0 {
				if werr != EINTR { return .Failed, .Failed } // ECHILD is never a proved reap
			} else {
				trust_wait(-1, 0, stop)
			}
		}
	}
}
