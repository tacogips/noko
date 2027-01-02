#+test
#+build darwin
package providertransport

// Offline tests of the reservation, claim and drain logic with the real worker
// thread and real forked stand-in children. Every test owns its slot and its
// children, so nothing is shared and no unrelated PID is ever signaled. The
// real helper, the suspended spawn and the identity checks run only in the
// native fixture (tests/provider_transport/launch). A test build never starts
// itself as a helper.

import "core:c"
import "core:mem"
// Only the witness replay uses these, and only when traces are passed in.
@(require) import "core:encoding/json"
@(require) import "core:fmt"
@(require) import "core:log"
@(require) import "core:os"
@(require) import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

foreign import lt "system:c"

@(default_calling_convention = "c")
foreign lt {
	@(private = "file", link_name = "fork")
	l_fork :: proc() -> c.int ---
	@(private = "file", link_name = "_exit")
	l_exit :: proc(code: c.int) -> ! ---
}

@(private = "file")
Fx :: struct {
	launches: int, // atomic
	fail:     bool,
}

@(private = "file")
STAND_IN_SECONDS :: 120

@(private = "file")
seam :: proc(ctx: rawptr, child_fd, parent_fd: c.int) -> (c.int, bool) {
	fx := (^Fx)(ctx)
	sync.atomic_add(&fx.launches, 1)
	if fx.fail { return 0, false }
	pid := l_fork()
	if pid < 0 { return 0, false }
	if pid == 0 {
		for fd in 0 ..< 1024 {
			_ = c_close(c.int(fd))
		}
		// Stalled until it is killed. It ends by itself long after any case, so a
		// cleanup that gave up leaves nothing behind. That exit is no reap.
		for _ in 0 ..< STAND_IN_SECONDS {
			_ = c_poll(nil, 0, 1000)
		}
		l_exit(0)
	}
	return pid, true
}

@(private = "file")
Ctl :: struct {
	cancel_after_ns:   i64, // zero for never
	began:             i64,
	h:                 Handle,
	reentered:         Reserve_Status,
	probe_reserve:     bool,
	cancel_spawned:    ^Trust_Slot, // cancels once this slot owns a child
	cancel_post_spawn: ^Trust_Slot, // elapsed threshold and acknowledged barrier
	spawned_pid:       c.int, // the PID that cancel saw
	cancel_pre_spawn:  ^Trust_Slot, // waits for the held worker to reach Before_Spawn
	pre_spawn_entered: bool,
}

@(private = "file")
c_cancelled :: proc(ctx: rawptr) -> bool {
	cx := (^Ctl)(ctx)
	if s := cx.cancel_spawned; s != nil {
		sync.mutex_lock(&s.mu)
		defer sync.mutex_unlock(&s.mu)
		if s.live != 0 {
			cx.spawned_pid = s.live
			return true
		}
	}
	if cx.cancel_after_ns > 0 {
		if tick_ns() - cx.began < cx.cancel_after_ns { return false }
	} else if cx.cancel_post_spawn == nil { return false }
	if s := cx.cancel_post_spawn; s != nil {
		sync.mutex_lock(&s.mu)
		defer sync.mutex_unlock(&s.mu)
		if sync.atomic_load(&s.job.held[.After_Spawn]) != POST_SPAWN_ENTERED || s.live <= 0 { return false }
		cx.spawned_pid = s.live
	}
	if s := cx.cancel_pre_spawn; s != nil {
		if sync.atomic_load(&s.job.held[.Before_Spawn]) != PRE_SPAWN_ENTERED { return false }
		cx.pre_spawn_entered = true
	}
	return true
}

@(test)
elapsed_cancel_waits_for_a_live_child_at_the_post_spawn_barrier :: proc(t: ^testing.T) {
	slot: Trust_Slot
	ctl := Ctl{cancel_after_ns = 1, began = tick_ns() - MS_TO_NS, cancel_post_spawn = &slot}
	sync.atomic_store(&slot.job.held[.After_Spawn], POST_SPAWN_ARMED)
	testing.expect(t, !c_cancelled(&ctl))
	slot.live = 42
	testing.expect(t, !c_cancelled(&ctl))
	sync.atomic_store(&slot.job.held[.After_Spawn], POST_SPAWN_ENTERED)
	slot.live = 0
	testing.expect(t, !c_cancelled(&ctl))
	slot.live = 42
	testing.expect(t, c_cancelled(&ctl))
	testing.expect_value(t, ctl.spawned_pid, c.int(42))
}

@(test)
elapsed_cancel_waits_for_pre_spawn_entry :: proc(t: ^testing.T) {
	slot: Trust_Slot
	ctl := Ctl{cancel_after_ns = 1, began = tick_ns() - MS_TO_NS, cancel_pre_spawn = &slot}
	sync.atomic_store(&slot.job.held[.Before_Spawn], PRE_SPAWN_ARMED)
	testing.expect(t, !c_cancelled(&ctl))
	testing.expect(t, !ctl.pre_spawn_entered)
	sync.atomic_store(&slot.job.held[.Before_Spawn], PRE_SPAWN_ENTERED)
	testing.expect(t, c_cancelled(&ctl))
	testing.expect(t, ctl.pre_spawn_entered)
}

@(private = "file")
c_revoked :: proc(ctx: rawptr) -> bool {
	cx := (^Ctl)(ctx)
	if cx.probe_reserve { cx.reentered = reserve_guarded(cx.h, {connect = time.Second, request = time.Second, idle = time.Second}) }
	return false
}

@(private = "file")
c_now :: proc(ctx: rawptr) -> i64 { return 0 }

@(private = "file")
LIM :: http.Limits{connect = 5 * time.Second, request = 5 * time.Second, idle = 5 * time.Second}

// Refuses every allocation, so that one open or one thread creation fails.
@(private = "file")
refuse_alloc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(private = "file")
REFUSING :: mem.Allocator{procedure = refuse_alloc}

// Opens a session on the slot. Records nothing, so a refused setup can be a
// control. The session is wired only when it opened.
@(private = "file")
bind_slot :: proc(ctl: ^Ctl, slot: ^Trust_Slot, fx: ^Fx, allocator: mem.Allocator) -> (Handle, ^State, Open_Status) {
	ctl.began = tick_ns()
	h, status := open(.OpenAi, "", Control{ctx = ctl, cancelled = c_cancelled, revoked = c_revoked, now_ms = c_now, end_ms = 120_000}, allocator)
	if status != .Ok { return nil, nil, status }
	st := state_of(rawptr(h))
	st.native.slot = slot
	st.native.launch = seam
	st.native.launch_ctx = fx
	ctl.h = h
	return h, st, status
}

// A case returns at once when ok is false, before it touches the state.
@(private = "file")
open_slot :: proc(t: ^testing.T, ctl: ^Ctl, slot: ^Trust_Slot, fx: ^Fx, loc := #caller_location) -> (h: Handle, st: ^State, ok: bool) {
	status: Open_Status
	h, st, status = bind_slot(ctl, slot, fx, context.allocator)
	ok = testing.expect_value(t, status, Open_Status.Ok, loc = loc)
	return
}

// The child the slot owns, read under its mutex. Only a positive PID is one.
@(private = "file")
owned_pid :: proc(t: ^testing.T, slot: ^Trust_Slot, loc := #caller_location) -> (pid: c.int, ok: bool) {
	sync.mutex_lock(&slot.mu)
	pid = slot.live
	sync.mutex_unlock(&slot.mu)
	ok = testing.expect(t, pid > 0, "the slot owns no child", loc = loc)
	return
}

// One non-blocking wait: its result and, when that is negative, the error.
@(private = "file")
Wait_Proc :: proc(ctx: rawptr, pid: c.int) -> (result: c.int, error: c.int)

@(private = "file")
system_wait :: proc(ctx: rawptr, pid: c.int) -> (result: c.int, error: c.int) {
	status: c.int
	result = c_waitpid(pid, &status, WNOHANG)
	if result < 0 { error = c_errno_loc()^ }
	return
}

@(private = "file")
WAIT_TRIES :: 32

// True only when the exact wait says this child was already reaped. A PID of
// zero or below names a group, so nothing is waited for.
@(private = "file")
gone_by :: proc(pid: c.int, wait: Wait_Proc, ctx: rawptr) -> bool {
	if pid <= 0 { return false }
	for _ in 0 ..< WAIT_TRIES {
		result, error := wait(ctx, pid)
		if result != -1 { return false } // live, or reaped only now
		if error != EINTR { return error == ECHILD }
	}
	return false
}

// The diagnostic wait reaps, so it runs only on a child nobody can still own:
// the worker is finished, ownership is not lost and the slot holds the PID in no
// place. Drainer threads are joined by the caller. A failed gate waits nothing.
@(private = "file")
gone_after :: proc(slot: ^Trust_Slot, pid: c.int, wait: Wait_Proc, ctx: rawptr) -> bool {
	sync.mutex_lock(&slot.mu)
	owned := slot.live == pid || slot.retained == pid
	lost := sync.atomic_load(&slot.poisoned) != 0
	finished := sync.atomic_load(&slot.job.state) == JOB_IDLE || sync.atomic_load(&slot.job.done) != 0
	sync.mutex_unlock(&slot.mu)
	if pid <= 0 || owned || lost || !finished { return false }
	return gone_by(pid, wait, ctx)
}

@(private)
gone :: proc(slot: ^Trust_Slot, pid: c.int) -> bool {
	return gone_after(slot, pid, system_wait, nil)
}

// The timing marks, copied under the mutex every write of them holds.
@(private = "file")
timing_of :: proc(slot: ^Trust_Slot) -> Launch_Timing {
	sync.mutex_lock(&slot.mu)
	defer sync.mutex_unlock(&slot.mu)
	return slot.timing
}

@(private = "file")
Holder :: enum u8 {Live, Retained}

// The one guard of a directly forked stand-in. Nothing is published for a
// refused fork.
@(private = "file")
acquire_child :: proc(slot: ^Trust_Slot, fx: ^Fx, holder: Holder) -> (pid: c.int, ok: bool) {
	pid, ok = seam(fx, -1, -1)
	if !ok || pid <= 0 { return 0, false }
	sync.atomic_store(&slot.busy, 1)
	switch holder {
	case .Live:
		slot.live = pid
	case .Retained:
		slot.retained = pid
		sync.atomic_store(&slot.violation, 1)
	}
	return pid, true
}

@(private = "file")
Verdict :: enum u8 {
	Free,
	Timed_Out,
	Poisoned,
	Invalid, // busy with no worker and no PID, nothing can progress it
}

@(private = "file")
Reap_Proc :: #type proc(ctx: rawptr, slot: ^Trust_Slot) -> bool

@(private = "file")
supervisor_reap :: proc(ctx: rawptr, slot: ^Trust_Slot) -> bool {
	return trust_slot_reap(slot)
}

@(private = "file")
counted_reap :: proc(ctx: rawptr, slot: ^Trust_Slot) -> bool {
	(^int)(ctx)^ += 1
	return trust_slot_reap(slot)
}

// Supervises until the slot is free or cannot become free, never past limit_ns.
// A success after the deadline is still a miss. Call after the slot's owners
// have returned.
@(private = "file")
probe_slot :: proc(slot: ^Trust_Slot, limit_ns: i64, reap: Reap_Proc = supervisor_reap, ctx: rawptr = nil) -> Verdict {
	end := tick_ns() + limit_ns
	for {
		freed := reap(ctx, slot)
		late := tick_ns() > end
		if freed { return .Timed_Out if late else .Free }
		sync.mutex_lock(&slot.mu)
		idle := sync.atomic_load(&slot.job.state) == JOB_IDLE
		finished := idle || sync.atomic_load(&slot.job.done) != 0
		poisoned := sync.atomic_load(&slot.poisoned) != 0
		stuck := idle && sync.atomic_load(&slot.busy) != 0 && slot.retained == 0
		sync.mutex_unlock(&slot.mu)
		if poisoned && finished { return .Poisoned }
		if !poisoned && stuck { return .Invalid }
		if late { return .Timed_Out }
		_ = c_poll(nil, 0, 1)
	}
}

// The PID operations of a disposal, so that a control can script them.
@(private = "file")
Dispose_Ops :: struct {
	ctx:   rawptr,
	wait:  proc(ctx: rawptr, pid, options: c.int) -> (result: c.int, error: c.int),
	kill:  proc(ctx: rawptr, pid, sig: c.int) -> c.int,
	now:   proc(ctx: rawptr) -> i64, // monotonic
	delay: proc(ctx: rawptr), // called without the slot mutex
}

@(private = "file")
dispose_wait :: proc(ctx: rawptr, pid, options: c.int) -> (result: c.int, error: c.int) {
	status: c.int
	result = c_waitpid(pid, &status, options)
	if result < 0 { error = c_errno_loc()^ }
	return
}

@(private = "file")
dispose_kill :: proc(ctx: rawptr, pid, sig: c.int) -> c.int { return c_kill(pid, sig) }

@(private = "file")
dispose_now :: proc(ctx: rawptr) -> i64 { return tick_ns() }

@(private = "file")
dispose_delay :: proc(ctx: rawptr) { _ = c_poll(nil, 0, 5) }

@(private = "file")
SYSTEM_DISPOSE :: Dispose_Ops{wait = dispose_wait, kill = dispose_kill, now = dispose_now, delay = dispose_delay}

// Both bounds cover one whole disposal, both owner fields together.
@(private = "file")
DISPOSE_TRIES :: 400
@(private = "file")
DISPOSE_NS :: 2 * SECOND_NS

// Waits for and kills the one PID that field owns, never blocking. True only
// when the wait returned that PID, which alone clears the field. A spent budget
// keeps the owner. A lost identity keeps it too and poisons the slot, so no
// later pass touches the PID.
@(private = "file")
dispose_owner :: proc(slot: ^Trust_Slot, field: ^c.int, ops: Dispose_Ops, tries: ^int, end_ns: i64) -> bool {
	sync.mutex_lock(&slot.mu)
	owned := field^
	sync.mutex_unlock(&slot.mu)
	if owned <= 0 { return false }
	for tries^ < DISPOSE_TRIES && ops.now(ops.ctx) < end_ns {
		tries^ += 1
		sync.mutex_lock(&slot.mu)
		if field^ != owned || sync.atomic_load(&slot.poisoned) != 0 {
			sync.mutex_unlock(&slot.mu)
			return false
		}
		result, error := ops.wait(ops.ctx, owned, WNOHANG)
		reaped := result == owned
		lost := !reaped && result != 0 && !(result == -1 && error == EINTR)
		switch {
		case reaped:
			field^ = 0
		case lost:
			sync.atomic_store(&slot.poisoned, 1)
			sync.atomic_store(&slot.violation, 1)
		case result == 0:
			_ = ops.kill(ops.ctx, owned, SIGKILL) // a failure shows at the next wait
		}
		sync.mutex_unlock(&slot.mu)
		if reaped { return true }
		if lost { return false }
		ops.delay(ops.ctx)
	}
	sync.atomic_store(&slot.violation, 1) // a missed bound
	return false
}

// Lifts each test hold, joins the outstanding worker outside the mutex and
// disposes of the exact children the slot still owns. It clears no violation or
// poison. False when an owner or the job is left, and the slot then stays busy
// with it. Calling it again is safe: only what is still owned is touched.
@(private = "file")
dispose_with :: proc(slot: ^Trust_Slot, ops: Dispose_Ops) -> bool {
	j := &slot.job
	for &held in j.held { sync.atomic_store(&held, 0) }
	sync.atomic_store(&j.guard_hold, 0)
	sync.mutex_lock(&slot.mu)
	th: ^thread.Thread
	if sync.atomic_load(&j.state) != JOB_IDLE {
		sync.atomic_store(&j.abort, 1)
		th = j.thread
	}
	sync.mutex_unlock(&slot.mu)
	slot_notify(slot)
	released := false
	if th != nil {
		thread.join(th) // lifetime: the callers have returned, only this frame claims the job
		sync.mutex_lock(&slot.mu)
		claimed, fd, step := job_claim_locked(slot, false)
		sync.mutex_unlock(&slot.mu)
		if step == .Claim {
			job_dispose(claimed, fd)
			released = true
		}
	}
	tries := 0
	end := ops.now(ops.ctx) + DISPOSE_NS
	for field in ([?]^c.int{&slot.live, &slot.retained}) {
		if dispose_owner(slot, field, ops, &tries, end) { released = true }
	}
	// Only what was really disposed of frees a slot, and slot_try_free refuses
	// while an owner, the job or poison remains.
	if released && sync.atomic_load(&slot.busy) != 0 { _ = slot_try_free(slot) }
	sync.mutex_lock(&slot.mu)
	defer sync.mutex_unlock(&slot.mu)
	return slot.live == 0 && slot.retained == 0 && sync.atomic_load(&j.state) == JOB_IDLE
}

// The mandatory cleanup of a fixture slot, deferred before anything is acquired
// so that it runs after every session is released. A failure is reported here,
// also after an early return.
// lifetime: every slot that can own a child is static, one per case and row, so
// an owner that could not be disposed of stays reachable and is never reused.
@(private)
dispose_slot :: proc(t: ^testing.T, slot: ^Trust_Slot, loc := #caller_location) -> bool {
	return testing.expect(t, dispose_with(slot, SYSTEM_DISPOSE), "the fixture could not dispose of its slot", loc = loc)
}

// The bounded probe must free the slot. A miss stays a failure although the
// cleanup then finishes the work.
@(private)
expect_disposed :: proc(t: ^testing.T, slot: ^Trust_Slot, limit_ms: i64, loc := #caller_location) -> bool {
	verdict := probe_slot(slot, limit_ms * MS_TO_NS)
	ok := testing.expect_value(t, verdict, Verdict.Free, loc = loc)
	disposed := dispose_slot(t, slot, loc)
	return ok && disposed
}

// True only when the guard ended the job and drained the child by itself within
// the bound, with no owner involved.
@(private = "file")
await_guard :: proc(slot: ^Trust_Slot, bound_ns: i64) -> bool {
	if !await_worker(slot, bound_ns) { return false }
	sync.mutex_lock(&slot.mu)
	defer sync.mutex_unlock(&slot.mu)
	return sync.atomic_load(&slot.job.state) == JOB_ENDED && slot.live == 0 && slot.retained == 0 && slot.timing.reap_ns > 0
}

@(private = "file")
Scripted_Waits :: struct {
	errors: []c.int, // one per call, the last one repeats
	calls:  int,
}

@(private = "file")
scripted_wait :: proc(ctx: rawptr, pid: c.int) -> (result: c.int, error: c.int) {
	w := (^Scripted_Waits)(ctx)
	error = w.errors[min(w.calls, len(w.errors) - 1)]
	w.calls += 1
	return -1, error
}

@(test)
a_child_is_gone_only_on_echild_for_an_owned_pid :: proc(t: ^testing.T) {
	echild := [?]c.int{ECHILD}
	for pid in ([?]c.int{0, -1}) {
		w := Scripted_Waits{errors = echild[:]}
		testing.expect(t, !gone_by(pid, scripted_wait, &w))
		testing.expect_value(t, w.calls, 0)
	}
	interrupted := [?]c.int{EINTR}
	persistent := Scripted_Waits{errors = interrupted[:]}
	testing.expect(t, !gone_by(7, scripted_wait, &persistent))
	testing.expect_value(t, persistent.calls, WAIT_TRIES)
	invalid := [?]c.int{22} // EINVAL
	other := Scripted_Waits{errors = invalid[:]}
	testing.expect(t, !gone_by(7, scripted_wait, &other))
	then_reaped := [?]c.int{EINTR, ECHILD}
	retried := Scripted_Waits{errors = then_reaped[:]}
	testing.expect(t, gone_by(7, scripted_wait, &retried))
	testing.expect_value(t, retried.calls, 2)
}

@(private = "file")
Wait_Outcome :: enum u8 {Interrupted, Running, Exact, No_Child, Other_Error, Other_Pid}

// Scripted PID operations. No process exists and no signal is sent.
@(private = "file")
Dispose_Record :: struct {
	script:      []Wait_Outcome, // one per wait, the last one repeats
	pids:        [2]c.int, // the only PIDs a call may name
	last:        Wait_Outcome,
	waits:       int,
	kills:       int,
	delays:      int,
	bad:         bool, // a blocking wait, a foreign PID or an unprovoked signal
	kill_result: c.int,
	now_ns:      i64,
	step_ns:     i64, // what each clock read adds
	replace:     ^c.int, // an owner field that the next delay gives another PID
}

@(private = "file")
scripted_dispose_wait :: proc(ctx: rawptr, pid, options: c.int) -> (result: c.int, error: c.int) {
	r := (^Dispose_Record)(ctx)
	if options != WNOHANG || pid <= 0 || (pid != r.pids[0] && pid != r.pids[1]) { r.bad = true }
	r.last = r.script[min(r.waits, len(r.script) - 1)]
	r.waits += 1
	switch r.last {
	case .Interrupted: return -1, EINTR
	case .Running:     return 0, 0
	case .Exact:       return pid, 0
	case .No_Child:    return -1, ECHILD
	case .Other_Error: return -1, 22 // EINVAL
	case .Other_Pid:   return pid + 1, 0
	}
	return -1, ECHILD
}

@(private = "file")
scripted_dispose_kill :: proc(ctx: rawptr, pid, sig: c.int) -> c.int {
	r := (^Dispose_Record)(ctx)
	if r.last != .Running || sig != SIGKILL || (pid != r.pids[0] && pid != r.pids[1]) { r.bad = true }
	r.kills += 1
	return r.kill_result
}

@(private = "file")
scripted_dispose_now :: proc(ctx: rawptr) -> i64 {
	r := (^Dispose_Record)(ctx)
	now := r.now_ns
	r.now_ns += r.step_ns
	return now
}

@(private = "file")
scripted_dispose_delay :: proc(ctx: rawptr) {
	r := (^Dispose_Record)(ctx)
	r.delays += 1
	if r.replace != nil {
		r.replace^ += 1
		r.replace = nil
	}
}

// lifetime: the record is the caller's and outlives every call through the ops.
@(private = "file")
scripted_ops :: proc(r: ^Dispose_Record) -> Dispose_Ops {
	return {ctx = r, wait = scripted_dispose_wait, kill = scripted_dispose_kill, now = scripted_dispose_now, delay = scripted_dispose_delay}
}

@(private = "file")
SCRIPTED_PID :: c.int(4242)

// A busy slot whose one owner field names a PID that no process stands behind.
@(private = "file")
scripted_owner :: proc(slot: ^Trust_Slot, holder: Holder) -> (field: ^c.int) {
	field = &slot.live if holder == .Live else &slot.retained
	sync.atomic_store(&slot.busy, 1)
	field^ = SCRIPTED_PID
	return
}

@(test)
a_disposal_releases_only_on_its_exact_wait :: proc(t: ^testing.T) {
	retried := [?]Wait_Outcome{.Interrupted, .Running, .Exact}
	unsignaled := [?]Wait_Outcome{.Running, .Running, .Exact}
	Row :: struct { script: []Wait_Outcome, kill_result: c.int, kills: int }
	for holder in ([?]Holder{.Live, .Retained}) {
		for row in ([?]Row{{retried[:], 0, 1}, {unsignaled[:], -1, 2}}) {
			slot: Trust_Slot
			field := scripted_owner(&slot, holder)
			r := Dispose_Record{script = row.script, pids = {SCRIPTED_PID, SCRIPTED_PID}, kill_result = row.kill_result}
			testing.expect(t, dispose_with(&slot, scripted_ops(&r)))
			testing.expect_value(t, r.waits, 3)
			testing.expect_value(t, r.delays, 2)
			testing.expect_value(t, r.kills, row.kills)
			testing.expect(t, !r.bad)
			testing.expect_value(t, field^, c.int(0))
			testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
			testing.expect_value(t, sync.atomic_load(&slot.violation), u32(0))
		}
	}
}

@(test)
an_exhausted_disposal_keeps_its_owner_for_a_later_pass :: proc(t: ^testing.T) {
	interrupted := [?]Wait_Outcome{.Interrupted}
	running := [?]Wait_Outcome{.Running}
	exact := [?]Wait_Outcome{.Exact}
	Row :: struct { script: []Wait_Outcome, kill_result: c.int, kills: int }
	for holder in ([?]Holder{.Live, .Retained}) {
		for row in ([?]Row{{interrupted[:], 0, 0}, {running[:], -1, DISPOSE_TRIES}}) {
			slot: Trust_Slot
			field := scripted_owner(&slot, holder)
			r := Dispose_Record{script = row.script, pids = {SCRIPTED_PID, SCRIPTED_PID}, kill_result = row.kill_result}
			testing.expect(t, !dispose_with(&slot, scripted_ops(&r)))
			testing.expect_value(t, r.waits, DISPOSE_TRIES)
			testing.expect_value(t, r.kills, row.kills)
			testing.expect_value(t, field^, SCRIPTED_PID)
			testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
			testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
			testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(0))
			fx: Fx
			ch: Trust_Child
			trust_child_init(&ch)
			testing.expect_value(t, trust_prepare(&slot, &ch, exit_seam, &fx), Op.Failed) // no reuse
			testing.expect_value(t, sync.atomic_load(&fx.launches), 0)

			r.script, r.waits = exact[:], 0
			testing.expect(t, dispose_with(&slot, scripted_ops(&r)))
			testing.expect_value(t, r.waits, 1)
			testing.expect_value(t, r.kills, row.kills)
			testing.expect_value(t, field^, c.int(0))
			testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
			testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1)) // the miss stays recorded

			sync.atomic_store(&slot.busy, 1) // a later admission, which a repeat must not release
			testing.expect(t, dispose_with(&slot, scripted_ops(&r)))
			testing.expect_value(t, r.waits, 1)
			testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
			testing.expect(t, !r.bad)
		}
	}
}

@(test)
a_disposal_stops_every_pid_operation_on_a_lost_identity :: proc(t: ^testing.T) {
	for holder in ([?]Holder{.Live, .Retained}) {
		for outcome in ([?]Wait_Outcome{.No_Child, .Other_Error, .Other_Pid}) {
			slot: Trust_Slot
			field := scripted_owner(&slot, holder)
			script := [1]Wait_Outcome{outcome}
			r := Dispose_Record{script = script[:], pids = {SCRIPTED_PID, SCRIPTED_PID}}
			for _ in 0 ..< 2 { // the repeat finds the latched loss
				testing.expect(t, !dispose_with(&slot, scripted_ops(&r)))
				testing.expect_value(t, r.waits, 1)
				testing.expect_value(t, r.kills, 0)
				testing.expect_value(t, field^, SCRIPTED_PID)
				testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
				testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))
				testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
			}
			testing.expect(t, !r.bad)
		}
	}
}

@(test)
a_disposal_touches_no_poisoned_nonpositive_or_replaced_pid :: proc(t: ^testing.T) {
	interrupted := [?]Wait_Outcome{.Interrupted}
	for holder in ([?]Holder{.Live, .Retained}) {
		poisoned: Trust_Slot
		field := scripted_owner(&poisoned, holder)
		sync.atomic_store(&poisoned.poisoned, 1)
		r := Dispose_Record{script = interrupted[:], pids = {SCRIPTED_PID, SCRIPTED_PID}}
		testing.expect(t, !dispose_with(&poisoned, scripted_ops(&r)))
		testing.expect_value(t, r.waits + r.kills, 0)
		testing.expect_value(t, field^, SCRIPTED_PID)
		testing.expect_value(t, sync.atomic_load(&poisoned.busy), u32(1))

		negative: Trust_Slot
		field = scripted_owner(&negative, holder)
		field^ = -1
		testing.expect(t, !dispose_with(&negative, scripted_ops(&r)))
		testing.expect_value(t, r.waits + r.kills, 0)
		testing.expect_value(t, sync.atomic_load(&negative.busy), u32(1))

		replaced: Trust_Slot
		field = scripted_owner(&replaced, holder)
		r.replace = field
		testing.expect(t, !dispose_with(&replaced, scripted_ops(&r)))
		testing.expect_value(t, r.waits, 1)
		testing.expect_value(t, r.kills, 0)
		testing.expect_value(t, field^, SCRIPTED_PID + 1)
		testing.expect_value(t, sync.atomic_load(&replaced.busy), u32(1))
		testing.expect(t, !r.bad)
	}
}

// One clock and one attempt cap bound both owner fields together.
@(test)
a_disposal_has_one_budget_for_both_owners :: proc(t: ^testing.T) {
	interrupted := [?]Wait_Outcome{.Interrupted}
	late: Trust_Slot
	field := scripted_owner(&late, .Live)
	// The first read sets the end, so the fourth attempt check reaches it.
	clock := Dispose_Record{script = interrupted[:], pids = {SCRIPTED_PID, SCRIPTED_PID}, step_ns = DISPOSE_NS / 4}
	testing.expect(t, !dispose_with(&late, scripted_ops(&clock)))
	testing.expect_value(t, clock.waits, 3)
	testing.expect_value(t, field^, SCRIPTED_PID)
	testing.expect_value(t, sync.atomic_load(&late.violation), u32(1))
	testing.expect(t, !clock.bad)

	both := [?]Wait_Outcome{.Exact, .Exact}
	stuck := [?]Wait_Outcome{.Exact, .Interrupted}
	second := SCRIPTED_PID + 100
	freed: Trust_Slot
	sync.atomic_store(&freed.busy, 1)
	freed.live, freed.retained = SCRIPTED_PID, second
	r := Dispose_Record{script = both[:], pids = {SCRIPTED_PID, second}}
	testing.expect(t, dispose_with(&freed, scripted_ops(&r)))
	testing.expect_value(t, r.waits, 2)
	testing.expect(t, freed.live == 0 && freed.retained == 0 && sync.atomic_load(&freed.busy) == 0)

	half: Trust_Slot
	sync.atomic_store(&half.busy, 1)
	half.live, half.retained = SCRIPTED_PID, second
	s := Dispose_Record{script = stuck[:], pids = {SCRIPTED_PID, second}}
	testing.expect(t, !dispose_with(&half, scripted_ops(&s)))
	testing.expect_value(t, s.waits, DISPOSE_TRIES)
	testing.expect_value(t, half.live, c.int(0))
	testing.expect_value(t, half.retained, second)
	testing.expect_value(t, sync.atomic_load(&half.busy), u32(1))
	testing.expect(t, !r.bad && !s.bad)
}

@(test)
a_refused_setup_leaves_nothing_to_dereference :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, st, status := bind_slot(&ctl, &slot, &fx, REFUSING)
	testing.expect_value(t, status, Open_Status.Allocation)
	testing.expect(t, h == nil && st == nil)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
}

@(test)
a_refused_worker_thread_leaves_the_slot_idle :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot) // in case the refusal does not hold
	ctl: Ctl
	h, _, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	old := context.allocator
	context.allocator = REFUSING // the thread object is the launch's one allocation
	status := reserve_guarded(h, LIM)
	context.allocator = old
	testing.expect_value(t, status, Reserve_Status.Allocation)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0)
	testing.expect(t, slot.job.thread == nil)
	expect_clean(t, &slot)
}

@(test)
a_delayed_worker_keeps_its_fixture_until_disposal :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS, cancel_pre_spawn = &slot}
	h, _, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	sync.atomic_store(&slot.job.held[.Before_Spawn], PRE_SPAWN_ARMED)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled) { return }
	expect_held_before_spawn(t, &slot, &ctl)
	testing.expect_value(t, probe_slot(&slot, 50 * MS_TO_NS), Verdict.Timed_Out)
	if !testing.expect(t, sync.atomic_load(&slot.job.state) != JOB_IDLE, "a held worker was disposed of") { return }
	sync.atomic_store(&slot.job.held[.Before_Spawn], 0)
	if !expect_disposed(t, &slot, 2000) { return }
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
	testing.expect(t, slot.job.thread == nil)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0)
}

@(private = "file")
expect_held_before_spawn :: proc(t: ^testing.T, slot: ^Trust_Slot, ctl: ^Ctl, loc := #caller_location) {
	testing.expect(t, ctl.pre_spawn_entered, loc = loc)
	testing.expect_value(t, sync.atomic_load(&slot.job.abort), u32(1), loc = loc)
	testing.expect_value(t, sync.atomic_load(&slot.job.done), u32(0), loc = loc)
	sync.mutex_lock(&slot.mu)
	live, retained, spawn_return := slot.live, slot.retained, slot.timing.spawn_return_ns
	sync.mutex_unlock(&slot.mu)
	testing.expect_value(t, live, c.int(0), loc = loc)
	testing.expect_value(t, retained, c.int(0), loc = loc)
	testing.expect_value(t, spawn_return, i64(0), loc = loc)
}

// Stands for what the dial does after its claim: only an Ok claim goes on.
@(private = "file")
claim_then :: proc(st: ^State, l: http.Limits, continued: ^int) -> Op {
	op := native_prepare(st, l)
	if op == .Ok { continued^ += 1 }
	return op
}

@(test)
an_expired_reservation_is_refused_at_the_transfer :: proc(t: ^testing.T) {
	end := i64(1_000_000)
	testing.expect(t, !claim_expired(end - 1, end))
	testing.expect(t, claim_expired(end, end))
	testing.expect(t, claim_expired(end + 1, end))

	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	// The guard cannot take the expired child first.
	sync.atomic_store(&slot.job.guard_hold, 1)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	pid, owned := owned_pid(t, &slot)
	if !owned { return }
	if !testing.expect(t, st.native.reservation.end_ns > tick_ns()) { return } // only the prepared lifetime is over
	expire_launch(&slot, tick_ns())

	// No dial: without the judgement after the claim this goes on, offline.
	continued := 0
	if !testing.expect_value(t, claim_then(st, LIM, &continued), Op.Timeout) { return }
	testing.expect_value(t, continued, 0)
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_CLAIMED) // the claim was won
	testing.expect(t, st.native.reservation.active)
	if !testing.expect(t, !st.native.reservation.transferred) { return }
	testing.expect(t, st.native.trust.state == .Empty && st.native.trust.pid == 0)
	if !testing.expect(t, native_unreserve(st)) { return }
	testing.expect(t, !native_unreserve(st))
	testing.expect(t, !st.facts.cleanup_failed)
	testing.expect(t, gone(&slot, pid))
	expect_clean(t, &slot)

	sync.atomic_store(&slot.job.guard_hold, 0)
	next_ctl: Ctl
	next, next_st, next_ok := open_slot(t, &next_ctl, &slot, &fx)
	if !next_ok { return }
	defer release(&next)
	if !testing.expect_value(t, reserve_guarded(next, LIM), Reserve_Status.Ok) { return }
	if !testing.expect_value(t, claim_then(next_st, LIM, &continued), Op.Ok) { return }
	testing.expect_value(t, continued, 1) // the recorder does see a fresh claim
	native_close(next_st)
	expect_clean(t, &slot)
}

@(test)
reserve_prepares_and_the_dial_only_claims :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_READY)
	pid, owned := owned_pid(t, &slot)
	if !owned { return }
	testing.expect(t, st.native.reservation.gen != 0)

	// A second reservation of the same session and a second claim are refused.
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Already_Reserved)
	if !testing.expect_value(t, native_prepare(st, LIM), Op.Ok) { return }
	testing.expect_value(t, native_prepare(st, LIM), Op.Failed)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1) // the claim spawned nothing
	testing.expect(t, st.native.trust.state == .Prepared && st.native.trust.pid == pid)

	native_close(st)
	testing.expect(t, gone(&slot, pid))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
	testing.expect(t, !st.facts.cleanup_failed)
}

@(test)
claim_needs_matching_or_tighter_limits :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	longer := LIM
	longer.idle += time.Nanosecond
	if !testing.expect_value(t, native_prepare(st, longer), Op.Failed) { return }
	tighter := LIM
	tighter.request -= time.Nanosecond
	testing.expect_value(t, native_prepare(st, tighter), Op.Ok)
}

@(test)
unsafe_limits_are_refused_before_any_launch :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, _, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, {connect = 11 * time.Second, request = time.Second, idle = time.Second}), Reserve_Status.Invalid_Limits)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
}

@(private = "file")
Admission :: struct {
	first:        Reserve_Status,
	second:       Reserve_Status,
	second_tried: bool,
	dropped:      bool,
}

// a reserves, b is tried against the held slot and a drops. Nothing follows a
// reservation that was not made.
@(private = "file")
admit_a_then_b :: proc(a: Handle, sa: ^State, b: Handle) -> (r: Admission) {
	r.first = reserve_guarded(a, LIM)
	if r.first != .Ok { return }
	r.second = reserve_guarded(b, LIM)
	r.second_tried = true
	r.dropped = native_unreserve(sa)
	return
}

@(test)
one_slot_admits_one_reservation_and_a_failed_launch_frees_it :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl_a, ctl_b: Ctl
	a, sa, a_ok := open_slot(t, &ctl_a, &slot, &fx)
	if !a_ok { return }
	defer release(&a)
	b, _, b_ok := open_slot(t, &ctl_b, &slot, &fx)
	if !b_ok { return }
	defer release(&b)
	r := admit_a_then_b(a, sa, b)
	if !testing.expect_value(t, r.first, Reserve_Status.Ok) { return }
	testing.expect_value(t, r.second, Reserve_Status.Launch_Failed)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	if !testing.expect(t, r.dropped) { return }
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))

	fx.fail = true
	if !testing.expect_value(t, reserve_guarded(b, LIM), Reserve_Status.Launch_Failed) { return }
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0)) // nothing outstanding after the failure
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
}

@(test)
a_refused_first_reservation_stops_the_admission_case :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx := Fx{fail = true}
	defer dispose_slot(t, &slot)
	ctl_a, ctl_b: Ctl
	a, sa, a_ok := open_slot(t, &ctl_a, &slot, &fx)
	if !a_ok { return }
	defer release(&a)
	b, sb, b_ok := open_slot(t, &ctl_b, &slot, &fx)
	if !b_ok { return }
	defer release(&b)
	r := admit_a_then_b(a, sa, b)
	testing.expect_value(t, r.first, Reserve_Status.Launch_Failed)
	testing.expect(t, !r.second_tried && !r.dropped)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	testing.expect(t, !sa.native.reservation.active && !sb.native.reservation.active) // nothing to claim
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
}

@(test)
an_unused_reservation_expires_by_itself :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	pid, owned := owned_pid(t, &slot)
	if !owned { return }
	expire_launch(&slot, tick_ns() + 30 * MS_TO_NS)
	if !testing.expect(t, await_guard(&slot, SECOND_NS), "the guard did not drain the child") { return }
	testing.expect(t, gone(&slot, pid))
	testing.expect_value(t, native_prepare(st, LIM), Op.Failed) // a late claim cannot win
	if !testing.expect(t, reservation_drop(st)) { return }
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
}

@(test)
a_held_guard_is_never_waited_behind :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	sync.atomic_store(&slot.job.guard_hold, 1)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	pid, owned := owned_pid(t, &slot)
	if !owned { return }
	expire_launch(&slot, tick_ns() + 30 * MS_TO_NS)
	testing.expect(t, !await_guard(&slot, 100 * MS_TO_NS), "a held guard drained the child")
	echild := [?]c.int{ECHILD}
	waits := Scripted_Waits{errors = echild[:]}
	testing.expect(t, !gone_after(&slot, pid, scripted_wait, &waits))
	testing.expect_value(t, waits.calls, 0) // the slot still owns the PID

	sync.atomic_store(&slot.job.guard_hold, 0)
	if !testing.expect(t, await_guard(&slot, 2 * SECOND_NS), "the guard did not drain the child") { return }
	testing.expect(t, gone(&slot, pid))
	testing.expect(t, reservation_drop(st))
}

@(test)
release_drains_within_the_cleanup_budget :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	pid, owned := owned_pid(t, &slot)
	if !owned { return }
	if !testing.expect(t, native_unreserve(st)) { return }
	tm := timing_of(&slot)
	testing.expectf(t, tm.return_ns - tm.detect_ns <= TRUST_CLEANUP_NS, "owner drain timing %v", tm)
	testing.expect(t, tm.reap_ns >= tm.kill_ns && tm.kill_ns >= tm.detect_ns)
	testing.expect(t, gone(&slot, pid))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	testing.expect(t, !native_unreserve(st)) // a second release finds nothing
}

@(test)
stop_before_the_pid_exists_misses_the_bound_and_stays_supervised :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS, cancel_pre_spawn = &slot}
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	sync.atomic_store(&slot.job.held[.Before_Spawn], PRE_SPAWN_ARMED)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled) { return }
	expect_held_before_spawn(t, &slot, &ctl)
	tm := timing_of(&slot) // the worker still runs
	span := tm.return_ns - tm.detect_ns
	testing.expect(t, span >= TRUST_CLEANUP_NS && span < TRUST_CLEANUP_NS + 100 * MS_TO_NS)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1)) // a miss is never success
	testing.expect(t, st.facts.cleanup_failed)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1)) // the slot keeps the worker
	testing.expect(t, !trust_slot_reap(&slot))
	sync.atomic_store(&slot.job.held[.Before_Spawn], 0)
	if !expect_disposed(t, &slot, 2000) { return }
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
	testing.expect(t, slot.job.thread == nil)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0) // a late worker never spawns
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
}

@(test)
stop_after_the_pid_exists_reaps_it_even_when_the_worker_is_blocked :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl := Ctl{cancel_spawned = &slot}
	h, _, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	// The worker publishes its PID before it reaches this hold. The cancel
	// probe waits for that publication, and the hold lasts through the drain.
	sync.atomic_store(&slot.job.held[.After_Spawn], 1)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled) { return }
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	testing.expect(t, ctl.spawned_pid > 0)
	tm := timing_of(&slot)
	testing.expect(t, tm.reap_ns > 0 && tm.reap_ns - tm.detect_ns <= TRUST_CLEANUP_NS)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1)) // the worker missed the bound
	testing.expect_value(t, sync.atomic_load(&slot.job.done), u32(0))
	sync.mutex_lock(&slot.mu)
	live := slot.live
	sync.mutex_unlock(&slot.mu)
	testing.expect_value(t, live, c.int(0))
	sync.atomic_store(&slot.job.held[.After_Spawn], 0)
	expect_disposed(t, &slot, 2000)
}

@(test)
a_prompt_stop_during_startup_drains_cleanly :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	prompt_stop_case(t, &slot)
}

@(test)
a_prompt_stop_waits_for_spawn_after_the_cancel_threshold :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	// This workload crosses the cancellation threshold before a child exists.
	sync.atomic_store(&slot.barrier_ms[.Before_Spawn], 40)
	prompt_stop_case(t, &slot)
}

@(private = "file")
prompt_stop_case :: proc(t: ^testing.T, slot: ^Trust_Slot) {
	fx: Fx
	defer dispose_slot(t, slot)
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS, cancel_post_spawn = slot}
	h, st, ok := open_slot(t, &ctl, slot, &fx)
	if !ok { return }
	defer release(&h)
	sync.atomic_store(&slot.barrier_ms[.After_Spawn], 60) // shorter than the budget
	sync.atomic_store(&slot.job.held[.After_Spawn], POST_SPAWN_ARMED)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled) { return }
	tm := timing_of(slot)
	testing.expect(t, tm.return_ns - tm.detect_ns <= TRUST_CLEANUP_NS + 20 * MS_TO_NS)
	testing.expectf(t, sync.atomic_load(&slot.violation) == 0, "prompt stop cleanup timing %v", tm)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	testing.expect(t, !st.facts.cleanup_failed)
	expect_drain_order(t, tm)
	testing.expect(t, tm.spawn_return_ns > 0 && tm.spawn_return_ns <= tm.detect_ns)
	testing.expect(t, tm.reap_ns <= tm.worker_done_ns && tm.worker_done_ns <= tm.return_ns)
	testing.expect(t, gone(slot, ctl.spawned_pid))
}

@(test)
a_prompt_stop_retains_a_worker_delayed_past_cleanup :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	@(static) meeting: Launch_Meeting
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS, cancel_post_spawn = &slot}
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	meeting.schedule = .Prompt_Late
	slot.probe, slot.probe_ctx = schedule_launch, &meeting
	sync.atomic_store(&slot.barrier_ms[.After_Spawn], 60)
	sync.atomic_store(&slot.job.held[.After_Spawn], POST_SPAWN_ARMED)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled) { return }
	tm := timing_of(&slot)
	expect_drain_order(t, tm)
	testing.expect(t, tm.return_ns - tm.detect_ns >= TRUST_CLEANUP_NS)
	testing.expect(t, st.facts.cleanup_failed)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	expect_disposal_counts(t, &slot, 1, 0)
	if !expect_disposed(t, &slot, 2000) { return }
	testing.expect_value(t, sync.atomic_load(&meeting.seen[.After_Spawn_Barrier]), u32(1))
	testing.expect(t, gone(&slot, ctl.spawned_pid))
	expect_disposal_counts(t, &slot, 1, 1)
}

// Detection, invalidation, kill and reap in order, within one cleanup budget.
@(private = "file")
expect_drain_order :: proc(t: ^testing.T, tm: Launch_Timing, loc := #caller_location) {
	testing.expect(t, tm.detect_ns > 0, "no detection", loc = loc)
	testing.expect(t, tm.invalidate_ns >= tm.detect_ns, "invalidation before detection", loc = loc)
	testing.expect(t, tm.kill_ns >= tm.detect_ns, "kill before detection", loc = loc)
	testing.expect(t, tm.reap_ns >= tm.kill_ns, "reap before kill", loc = loc)
	testing.expect(t, tm.reap_ns - tm.detect_ns <= TRUST_CLEANUP_NS, "reap over budget", loc = loc)
}

@(private = "file")
Schedule :: enum {
	Observe, Startup_Wait, Startup_Before_Wait, Startup_Late, Prompt_Late,
	Owner_First, Guard_First, Concurrent, Guard_Held,
}

@(private = "file")
Launch_Meeting :: struct {
	schedule: Schedule, // set before the worker starts
	progress: sync.Futex,
	seen: [Launch_Probe]u32,
	failed, unblock: u32,
}

@(private = "file")
await_launch_point :: proc(m: ^Launch_Meeting, point: Launch_Probe) -> bool {
	end := tick_ns() + 2 * SECOND_NS
	for {
		sample := sync.atomic_load(&m.progress)
		if sync.atomic_load(&m.seen[point]) != 0 { return true }
		if tick_ns() >= end || sync.atomic_load(&m.unblock) != 0 {
			sync.atomic_store(&m.failed, 1)
			return false
		}
		wait_meeting(m, sample, end)
	}
}

@(private = "file")
wait_meeting :: proc(m: ^Launch_Meeting, sample: sync.Futex, end: i64) {
	remaining := end - tick_ns()
	if remaining > 0 { _ = sync.futex_wait_with_timeout(&m.progress, u32(sample), time.Duration(remaining)) }
}

@(private = "file")
notify_meeting :: proc(m: ^Launch_Meeting) {
	sync.atomic_add(&m.progress, sync.Futex(1))
	sync.futex_broadcast(&m.progress)
}

@(private)
wait_past_cleanup :: proc(s: ^Trust_Slot) {
	sync.mutex_lock(&s.mu)
	end := s.timing.detect_ns + TRUST_CLEANUP_NS + 40 * MS_TO_NS
	sync.mutex_unlock(&s.mu)
	for tick_ns() < end {
		sample := sync.atomic_load(&s.progress)
		slot_wait(s, sample, end, 5 * MS_TO_NS)
	}
}

@(test)
progress_published_between_the_snapshot_and_wait_is_observed :: proc(t: ^testing.T) {
	slot: Trust_Slot
	sample := sync.atomic_load(&slot.progress)
	slot_notify(&slot)
	end := tick_ns() + TRUST_CLEANUP_NS
	testing.expect(t, slot_wait(&slot, sample, end, TRUST_CLEANUP_NS), "already-published progress must bypass the timeout")
	testing.expect(t, !slot_wait(&slot, sample, tick_ns(), TRUST_CLEANUP_NS), "no wait begins at the deadline")
}

@(private = "file")
schedule_launch :: proc(s: ^Trust_Slot, point: Launch_Probe) {
	m := (^Launch_Meeting)(s.probe_ctx)
	startup_case := m.schedule == .Startup_Wait || m.schedule == .Startup_Before_Wait || m.schedule == .Startup_Late
	if point == .Owner_Wait && startup_case && sync.atomic_load(&m.seen[.Startup_Exchange]) == 0 { return }
	if _, first := sync.atomic_compare_exchange_strong(&m.seen[point], 0, 1); !first { return }
	notify_meeting(m)
	switch point {
	case .Startup_Exchange:
		if startup_case { _ = await_launch_point(m, .Owner_Wait) }
	case .After_Spawn_Barrier:
		if m.schedule == .Prompt_Late { wait_past_cleanup(s) }
	case .Owner_Wait:
		if m.schedule == .Startup_Before_Wait && !await_worker(s, 2 * SECOND_NS) {
			sync.atomic_store(&m.failed, 1)
		}
	case .Owner_Saw_Done:
		if m.schedule == .Startup_Late { wait_past_cleanup(s) }
	case .Guard_Wait:
		if m.schedule == .Owner_First { _ = await_launch_point(m, .Owner_Draining) }
		if m.schedule == .Concurrent { _ = await_launch_point(m, .Owner_Release) }
	case .Guard_Drained:
		if m.schedule == .Guard_First { _ = await_launch_point(m, .Owner_Draining) }
		if m.schedule == .Guard_Held {
			end := tick_ns() + 2 * SECOND_NS
			for {
				sample := sync.atomic_load(&m.progress)
				if sync.atomic_load(&m.unblock) != 0 { break }
				if tick_ns() >= end {
					sync.atomic_store(&m.failed, 1)
					break
				}
				wait_meeting(m, sample, end)
			}
		}
	case .Owner_Draining:
		if m.schedule == .Owner_First {
			remaining := timing_of(s).detect_ns + TRUST_CLEANUP_NS - tick_ns()
			if !await_worker(s, remaining) { sync.atomic_store(&m.failed, 1) }
		}
	case .Owner_Snapshot, .Owner_Release, .Teardown_Drain, .Owner_Finish:
	}
}

@(private = "file")
unblock_launch :: proc(m: ^Launch_Meeting) {
	sync.atomic_store(&m.unblock, 1)
	notify_meeting(m)
}

@(private = "file")
expire_launch :: proc(s: ^Trust_Slot, expires: i64) {
	sync.atomic_store(&s.job.expire_ns, expires)
	slot_notify(s)
}

@(private)
expect_disposal_counts :: proc(t: ^testing.T, s: ^Trust_Slot, reaps, claims: int, loc := #caller_location) {
	sync.mutex_lock(&s.mu)
	got_reaps, got_claims := s.reaps, s.job_claims
	sync.mutex_unlock(&s.mu)
	testing.expect_value(t, got_reaps, reaps, loc = loc)
	testing.expect_value(t, got_claims, claims, loc = loc)
}

@(test)
a_guard_expiry_keeps_its_detection_through_a_later_release :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	pid, owned := owned_pid(t, &slot)
	if !owned { return }
	expire_launch(&slot, tick_ns() + 30 * MS_TO_NS)
	if !testing.expect(t, await_guard(&slot, SECOND_NS), "the guard did not drain the child") { return }
	worker := timing_of(&slot)
	wait_past_cleanup(&slot)
	if !testing.expect(t, native_unreserve(st)) { return }
	tm := timing_of(&slot)
	expect_drain_order(t, tm)
	testing.expect_value(t, tm.detect_ns, worker.detect_ns)
	testing.expect_value(t, tm.invalidate_ns, worker.invalidate_ns)
	testing.expect(t, tm.worker_done_ns >= tm.detect_ns)
	testing.expect(t, tm.return_ns >= tm.detect_ns)
	testing.expect(t, tm.return_ns > tm.detect_ns + TRUST_CLEANUP_NS)
	testing.expect(t, gone(&slot, pid))
	expect_disposal_counts(t, &slot, 1, 1)
	testing.expect(t, !native_unreserve(st))
	expect_clean(t, &slot)
}

@(test)
a_startup_failure_keeps_the_worker_detection :: proc(t: ^testing.T) {
	@(static) slots: [2]Trust_Slot
	@(static) meetings: [2]Launch_Meeting
	for schedule, i in ([?]Schedule{.Startup_Wait, .Startup_Before_Wait}) {
		startup_failure_case(t, &slots[i], &meetings[i], schedule)
	}
}

@(test)
too_late_to_observe_a_completed_startup_failure :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	@(static) meeting: Launch_Meeting
	startup_failure_case(t, &slot, &meeting, .Startup_Late)
}

@(private = "file")
startup_failure_case :: proc(t: ^testing.T, slot: ^Trust_Slot, meeting: ^Launch_Meeting, schedule: Schedule) {
	fx: Fx
	defer dispose_slot(t, slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, slot, &fx)
	if !ok { return }
	defer release(&h)
	meeting.schedule = schedule
	slot.probe, slot.probe_ctx = schedule_launch, meeting
	defer unblock_launch(meeting)
	// The stand-in closes its channel end and stays alive, so the exchange fails
	// with a live child and the owner only learns of it from the finished worker.
	st.native.reservation.seam_exchange = true
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Launch_Failed) { return }
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	tm := timing_of(slot)
	expect_drain_order(t, tm)
	// An owner detection would be later than the finished worker.
	testing.expect(t, tm.detect_ns <= tm.worker_done_ns)
	testing.expect(t, tm.invalidate_ns <= tm.worker_done_ns)
	testing.expect(t, tm.return_ns >= tm.worker_done_ns)
	for point in ([?]Launch_Probe{.Owner_Snapshot, .Owner_Wait, .Startup_Exchange, .Owner_Saw_Done}) {
		testing.expect_value(t, sync.atomic_load(&meeting.seen[point]), u32(1))
	}
	testing.expect_value(t, sync.atomic_load(&meeting.failed), u32(0))
	expect_disposal_counts(t, slot, 1, 1)
	if schedule == .Startup_Late {
		testing.expect(t, tm.return_ns - tm.detect_ns > TRUST_CLEANUP_NS)
		testing.expect(t, st.facts.cleanup_failed)
		testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
		testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
		testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
	} else {
		testing.expect(t, tm.return_ns - tm.detect_ns <= TRUST_CLEANUP_NS)
		testing.expect(t, !st.facts.cleanup_failed)
		expect_clean(t, slot)
	}
}

@(test)
an_owner_stop_keeps_its_detection_through_the_worker_drain :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl := Ctl{cancel_post_spawn = &slot}
	h, _, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	sync.atomic_store(&slot.barrier_ms[.After_Spawn], 60) // the worker detects only after the owner drained
	sync.atomic_store(&slot.job.held[.After_Spawn], POST_SPAWN_ARMED)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled) { return }
	tm := timing_of(&slot)
	expect_drain_order(t, tm)
	testing.expect(t, tm.invalidate_ns <= tm.kill_ns)
	testing.expect(t, tm.reap_ns <= tm.worker_done_ns)
	testing.expect(t, tm.return_ns >= tm.worker_done_ns)
	testing.expectf(t, tm.return_ns - tm.detect_ns <= TRUST_CLEANUP_NS, "owner drain timing %v", tm)
	expect_clean(t, &slot)
}

@(test)
generation_exhaustion_refuses_for_good :: proc(t: ^testing.T) {
	counter := max(u64) - 1
	testing.expect_value(t, generation_take(&counter), max(u64))
	testing.expect_value(t, generation_take(&counter), u64(0))
	testing.expect_value(t, generation_take(&counter), u64(0))
	fresh: u64
	a, b := generation_take(&fresh), generation_take(&fresh)
	testing.expect(t, a != 0 && b == a + 1)
}

@(test)
a_lost_pid_poisons_the_slot_and_is_never_signaled :: proc(t: ^testing.T) {
	// PID 1 is not our child: the exact wait reports ECHILD, which must not
	// count as a reap. The wait precedes any signal, so nothing is sent.
	@(static) slot: Trust_Slot
	sync.atomic_store(&slot.busy, 1)
	slot.retained = 1
	testing.expect(t, !trust_slot_reap(&slot))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))
	testing.expect(t, !trust_slot_reap(&slot))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	ch: Trust_Child
	trust_child_init(&ch)
	testing.expect_value(t, trust_prepare(&slot, &ch, nil, nil), Op.Failed)
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, _, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Launch_Failed)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0)
}

@(test)
reentry_from_a_control_callback_is_refused :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl := Ctl{probe_reserve = true}
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	testing.expect_value(t, ctl.reentered, Reserve_Status.Reentry)
	testing.expect(t, st.facts.reentry)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
}

// A meeting that a failed or late party leaves: everyone who waits for the rest
// sees the abort, so no thread waits for one that will not come.
@(private = "file")
Meet :: struct {
	arrived: int, // atomic
	abort:   u32, // atomic
	progress: sync.Futex,
}

@(private = "file")
MEET_NS :: 30 * SECOND_NS

@(private = "file")
meet :: proc(m: ^Meet, parties: int) -> bool {
	sync.atomic_add(&m.arrived, 1)
	notify_meet(m)
	end := tick_ns() + MEET_NS
	for {
		sample := sync.atomic_load(&m.progress)
		if sync.atomic_load(&m.arrived) >= parties { return true }
		if sync.atomic_load(&m.abort) != 0 { return false }
		remaining := end - tick_ns()
		if remaining <= 0 {
			abort_meet(m)
			return false
		}
		_ = sync.futex_wait_with_timeout(&m.progress, u32(sample), time.Duration(remaining))
	}
}

@(private = "file")
notify_meet :: proc(m: ^Meet) {
	sync.atomic_add(&m.progress, sync.Futex(1))
	sync.futex_broadcast(&m.progress)
}

@(private = "file")
abort_meet :: proc(m: ^Meet) {
	sync.atomic_store(&m.abort, 1)
	notify_meet(m)
}

@(private = "file")
RACERS :: 4

@(private = "file")
Racer :: struct {
	status: Reserve_Status,
	tried:  bool, // a zeroed status reads as Ok
	met:    bool,
	pid:    c.int, // the child its cancel saw
}

@(private = "file")
Racer_Job :: struct {
	slot:          ^Trust_Slot,
	fx:            ^Fx,
	meet:          ^Meet,
	out:           ^Racer, // written by this racer, read after its join
	refuse:        bool, // the injected open failure
	stop_on_spawn: bool, // cancels once the slot owns a child
}

@(private = "file")
race :: proc(job: Racer_Job) {
	ctl := Ctl{cancel_spawned = job.slot if job.stop_on_spawn else nil}
	h, _, status := bind_slot(&ctl, job.slot, job.fx, REFUSING if job.refuse else context.allocator)
	if status != .Ok {
		abort_meet(job.meet)
		return
	}
	defer release(&h)
	job.out.status = reserve_guarded(h, LIM)
	job.out.tried = true
	job.out.pid = ctl.spawned_pid
	// The winner holds the reservation until every contender has finished.
	job.out.met = meet(job.meet, RACERS)
}

// Races four reservations of one slot. A refused position is 1-based, zero for
// none. set_up is true only when every racer started, opened and met the rest.
@(private = "file")
run_race :: proc(slot: ^Trust_Slot, fx: ^Fx, refuse_thread, refuse_open: int, stop_on_spawn := false) -> (won: int, set_up: bool, racers: [RACERS]Racer) {
	threads: [RACERS]^thread.Thread
	m: Meet
	for i in 0 ..< RACERS {
		old := context.allocator
		context.allocator = REFUSING if refuse_thread == i + 1 else old // set here: an inner block would end it
		// lifetime: slot and fx are the caller's, m and racers[i] are this frame's. All are
		// used only until the join below.
		threads[i] = thread.create_and_start_with_poly_data(Racer_Job{slot = slot, fx = fx, meet = &m, out = &racers[i], refuse = refuse_open == i + 1, stop_on_spawn = stop_on_spawn}, race)
		context.allocator = old
		if threads[i] == nil {
			abort_meet(&m)
			break
		}
	}
	for th in threads {
		if th != nil { thread.destroy(th) }
	}
	set_up = true
	for r in racers {
		if r.tried && r.status == .Ok { won += 1 }
		set_up &&= r.met
	}
	return
}

@(test)
simultaneous_reservations_admit_exactly_one :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	won, set_up, _ := run_race(&slot, &fx, 0, 0)
	testing.expect(t, set_up, "a contender did not take part")
	testing.expect_value(t, won, 1)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	expect_clean(t, &slot)
}

@(test)
a_refused_contender_strands_nobody :: proc(t: ^testing.T) {
	@(static) slots: [RACERS]Trust_Slot
	for position in 1 ..= RACERS {
		row := &slots[position - 1]
		fx: Fx
		defer dispose_slot(t, row)
		began := tick_ns()
		_, set_up, _ := run_race(row, &fx, position, 0)
		testing.expect(t, !set_up, "a refused thread went unreported")
		testing.expect(t, tick_ns() - began < MEET_NS, "a peer waited out the meeting")
		expect_clean(t, row)
	}
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	began := tick_ns()
	_, set_up, _ := run_race(&slot, &fx, 0, 2)
	testing.expect(t, !set_up, "a refused open went unreported")
	testing.expect(t, tick_ns() - began < MEET_NS, "a peer waited out the meeting")
	expect_clean(t, &slot)
}

// The first racer's worker is held with its child spawned and the second thread
// is refused, so the frame is left with a retained launch.
@(test)
a_partial_race_leaves_a_retained_worker_that_is_finished :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	sync.atomic_store(&slot.job.held[.After_Spawn], 1)
	won, set_up, racers := run_race(&slot, &fx, 2, 0, stop_on_spawn = true)
	testing.expect(t, !set_up, "a refused thread went unreported")
	testing.expect_value(t, won, 0)
	first := racers[0]
	if !testing.expect(t, first.tried && first.pid > 0, "no child was published") { return }
	testing.expect_value(t, first.status, Reserve_Status.Cancelled)
	sync.mutex_lock(&slot.mu)
	retained := slot.job_retained
	sync.mutex_unlock(&slot.mu)
	if !testing.expect(t, retained, "the launch was not retained") { return }
	testing.expect_value(t, probe_slot(&slot, 50 * MS_TO_NS), Verdict.Timed_Out)

	sync.atomic_store(&slot.job.held[.After_Spawn], 0)
	if !expect_disposed(t, &slot, 2000) { return }
	testing.expect(t, gone(&slot, first.pid))
	testing.expect(t, slot.job.thread == nil)
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
	testing.expect_value(t, slot.job_retained, false)
	testing.expect_value(t, slot.retained, c.int(0))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
}

// Nothing outstanding and nothing latched, read under the slot mutex.
@(private = "file")
expect_clean :: proc(t: ^testing.T, slot: ^Trust_Slot, loc := #caller_location) {
	sync.mutex_lock(&slot.mu)
	poisoned, violation := sync.atomic_load(&slot.poisoned), sync.atomic_load(&slot.violation)
	live, retained := slot.live, slot.retained
	state, job_retained := sync.atomic_load(&slot.job.state), slot.job_retained
	busy := sync.atomic_load(&slot.busy)
	sync.mutex_unlock(&slot.mu)
	testing.expect_value(t, poisoned, u32(0), loc = loc)
	testing.expect_value(t, violation, u32(0), loc = loc)
	testing.expect_value(t, live, c.int(0), loc = loc)
	testing.expect_value(t, retained, c.int(0), loc = loc)
	testing.expect_value(t, state, JOB_IDLE, loc = loc)
	testing.expect_value(t, job_retained, false, loc = loc)
	testing.expect_value(t, busy, u32(0), loc = loc)
}

// A stand-in child that exits without ever answering the startup exchange.
@(private = "file")
exit_seam :: proc(ctx: rawptr, child_fd, parent_fd: c.int) -> (c.int, bool) {
	fx := (^Fx)(ctx)
	sync.atomic_add(&fx.launches, 1)
	pid := l_fork()
	if pid < 0 { return 0, false }
	if pid == 0 { l_exit(0) }
	return pid, true
}

@(test)
an_early_child_exit_fails_the_reservation_at_once :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	st.native.launch = exit_seam
	st.native.reservation.seam_exchange = true
	began := tick_ns()
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Launch_Failed) { return }
	testing.expect(t, tick_ns() - began < 2 * SECOND_NS, "the parent still held the child end")
	expect_clean(t, &slot)
}

@(test)
release_racing_the_guard_drains_exactly_once :: proc(t: ^testing.T) {
	fx: Fx
	@(static) raced: [48]Trust_Slot
	@(static) meetings: [len(raced)]Launch_Meeting
	for i in 0 ..< len(raced) {
		guard_release_case(t, &raced[i], &meetings[i], &fx, .Observe, i64(i % 8) * MS_TO_NS, c.int(i % 7))
	}
	@(static) failed: [8]Trust_Slot
	for i in 0 ..< len(failed) { // the worker fails after the spawn and drains by itself
		slot := &failed[i]
		defer dispose_slot(t, slot)
		ctl: Ctl
		h, st, ok := open_slot(t, &ctl, slot, &fx)
		if !ok { return }
		defer release(&h)
		st.native.launch = exit_seam
		st.native.reservation.seam_exchange = true
		if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Launch_Failed) { return }
		expect_clean(t, slot)
	}
}

@(test)
ordered_guard_and_owner_release_drains_exactly_once :: proc(t: ^testing.T) {
	@(static) slots: [3]Trust_Slot
	@(static) meetings: [len(slots)]Launch_Meeting
	fx: Fx
	for schedule, i in ([?]Schedule{.Owner_First, .Guard_First, .Concurrent}) {
		guard_release_case(t, &slots[i], &meetings[i], &fx, schedule, 0, 0)
	}
}

@(test)
a_guard_held_past_the_deadline_stays_supervised :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	@(static) meeting: Launch_Meeting
	fx: Fx
	guard_release_case(t, &slot, &meeting, &fx, .Guard_Held, 0, 0)
}

@(private = "file")
guard_release_case :: proc(t: ^testing.T, slot: ^Trust_Slot, m: ^Launch_Meeting, fx: ^Fx, schedule: Schedule, offset: i64, jitter: c.int) {
	defer dispose_slot(t, slot)
	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, slot, fx)
	if !ok { return }
	defer release(&h)
	m.schedule = schedule
	slot.probe, slot.probe_ctx = schedule_launch, m
	defer unblock_launch(m)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	pid, owned := owned_pid(t, slot)
	if !owned { return }
	if !testing.expect(t, await_launch_point(m, .Guard_Wait), "guard did not enter its wait") { return }
	if schedule != .Owner_First { expire_launch(slot, tick_ns() + offset) }
	if schedule == .Guard_First || schedule == .Guard_Held {
		if !testing.expect(t, await_launch_point(m, .Guard_Drained), "guard did not reap before release") { return }
	}
	if jitter != 0 { _ = c_poll(nil, 0, jitter) }
	released := native_unreserve(st)
	testing.expectf(t, released == (schedule != .Guard_Held), "%v release %v (expiry offset %v ns, jitter %v ms), timing %v",
		schedule, released, offset, jitter, timing_of(slot))
	testing.expect(t, !native_unreserve(st))
	if schedule == .Guard_Held {
		expect_disposal_counts(t, slot, 1, 0)
		tm := timing_of(slot)
		expect_drain_order(t, tm)
		testing.expect(t, tm.return_ns - tm.detect_ns >= TRUST_CLEANUP_NS)
		testing.expect_value(t, tm.worker_done_ns, i64(0))
		testing.expect(t, st.facts.cleanup_failed)
		testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
		testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
		sync.mutex_lock(&slot.mu)
		job_retained, kills := slot.job_retained, slot.kill_calls
		sync.mutex_unlock(&slot.mu)
		testing.expect(t, job_retained)
		testing.expect(t, !trust_slot_reap(slot))
		other_ctl: Ctl
		other, _, opened := open_slot(t, &other_ctl, slot, fx)
		if !opened { return }
		testing.expect_value(t, reserve_guarded(other, LIM), Reserve_Status.Launch_Failed)
		release(&other)
		wait_past_cleanup(slot)
		unblock_launch(m)
		if !expect_disposed(t, slot, 2000) { return }
		tm = timing_of(slot)
		testing.expect(t, tm.worker_done_ns > tm.detect_ns + TRUST_CLEANUP_NS)
		testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
		testing.expect_value(t, slot.kill_calls, kills)
	} else {
		testing.expect(t, !st.facts.cleanup_failed)
		expect_clean(t, slot)
		if schedule == .Owner_First {
			tm := timing_of(slot)
			testing.expect(t, tm.worker_done_ns > 0 && tm.worker_done_ns <= tm.kill_ns,
				"owner's release lets the guard finish before the owner's first signal")
		}
	}
	testing.expect_value(t, sync.atomic_load(&m.failed), u32(0))
	testing.expect(t, gone(slot, pid))
	expect_disposal_counts(t, slot, 1, 1)
}

@(private = "file")
Drainer_Job :: struct {
	slot: ^Trust_Slot,
	meet: ^Meet,
	ok:   ^bool, // written by this drainer, read after its join
}

@(private = "file")
drain_together :: proc(job: Drainer_Job) {
	if !meet(job.meet, 2) { return }
	job.ok^ = slot_drain_live(job.slot, tick_ns() + 2 * SECOND_NS)
}

// Two drainers of the child the slot owns. set_up is false when one did not
// start. The child is drained on every exit, and drained says that succeeded.
@(private = "file")
run_drainers :: proc(slot: ^Trust_Slot, refuse_thread: int) -> (ok: [2]bool, set_up, drained: bool) {
	threads: [2]^thread.Thread
	m: Meet
	set_up = true
	for i in 0 ..< len(threads) {
		old := context.allocator
		context.allocator = REFUSING if refuse_thread == i + 1 else old // set here: an inner block would end it
		// lifetime: slot is the caller's, m and ok are this frame's, joined below.
		threads[i] = thread.create_and_start_with_poly_data(Drainer_Job{slot = slot, meet = &m, ok = &ok[i]}, drain_together)
		context.allocator = old
		if threads[i] == nil {
			abort_meet(&m)
			set_up = false
			break
		}
	}
	for th in threads {
		if th != nil { thread.destroy(th) }
	}
	drained = slot_drain_live(slot, tick_ns() + 2 * SECOND_NS) // nothing is left when both ran
	return
}

@(test)
two_drainers_of_one_child_never_poison_the_slot :: proc(t: ^testing.T) {
	fx: Fx
	@(static) slots: [66]Trust_Slot
	for i in 0 ..< len(slots) {
		slot := &slots[i]
		defer dispose_slot(t, slot)
		pid, acquired := acquire_child(slot, &fx, .Live)
		if !testing.expect(t, acquired, "no stand-in child") { return }
		refused := i - 63 // the last two rows refuse the first and the second drainer
		ok, set_up, drained := run_drainers(slot, refused)
		testing.expect_value(t, set_up, refused <= 0)
		if set_up { testing.expect(t, ok[0] && ok[1]) }
		if !testing.expect(t, drained) { return }
		testing.expect(t, gone(slot, pid))
		if !testing.expect(t, slot_try_free(slot)) { return }
		expect_clean(t, slot)
	}
}

@(test)
a_lost_live_child_poisons_the_slot :: proc(t: ^testing.T) {
	// PID 1 is not our child, so the exact wait reports ECHILD and sends nothing.
	slot: Trust_Slot
	sync.atomic_store(&slot.busy, 1)
	slot.live = 1
	testing.expect(t, !slot_drain_live(&slot, tick_ns() + TRUST_CLEANUP_NS))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, slot.live, c.int(0))
	testing.expect(t, !slot_try_free(&slot))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
}

@(test)
an_aborted_job_stays_with_its_active_owner :: proc(t: ^testing.T) {
	slot: Trust_Slot
	sync.atomic_store(&slot.busy, 1)
	sync.atomic_store(&slot.job.state, JOB_ENDED)
	sync.atomic_store(&slot.job.abort, 1)
	sync.atomic_store(&slot.job.done, 1)
	sync.atomic_store(&slot.job.sock, -1)
	testing.expect(t, !trust_slot_reap(&slot)) // the owner has not given it up
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_ENDED)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	testing.expect(t, job_release(&slot, tick_ns()))
	testing.expect(t, slot_try_free(&slot))
	expect_clean(t, &slot)
}

@(private = "file")
Contender_Job :: struct {
	slot:     ^Trust_Slot,
	launches: ^int, // the owner's launch count, atomic
	fx:       ^Fx,
	meet:     ^Meet,
	stop:     ^u32, // atomic
}

@(private = "file")
contend :: proc(job: Contender_Job) {
	ctl: Ctl
	h, st, status := bind_slot(&ctl, job.slot, job.fx, context.allocator)
	if status != .Ok {
		abort_meet(job.meet)
		return
	}
	defer release(&h)
	if !meet(job.meet, 2) { return }
	end := tick_ns() + MEET_NS
	for sync.atomic_load(job.stop) == 0 && tick_ns() < end {
		if sync.atomic_load(job.launches) > 0 {
			_ = trust_slot_reap(job.slot)
			if reserve_guarded(h, LIM) == .Ok { _ = native_unreserve(st) }
		}
		_ = c_poll(nil, 0, 1)
	}
}

@(test)
contenders_during_an_owner_drain_take_nothing :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx, other: Fx
	defer dispose_slot(t, &slot)
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS, cancel_post_spawn = &slot}
	h, _, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	sync.atomic_store(&slot.barrier_ms[.After_Spawn], 60)
	sync.atomic_store(&slot.job.held[.After_Spawn], POST_SPAWN_ARMED)
	m: Meet
	stop: u32
	// lifetime: every pointer of the job is in this frame and the thread is joined here.
	th := thread.create_and_start_with_poly_data(Contender_Job{slot = &slot, launches = &fx.launches, fx = &other, meet = &m, stop = &stop}, contend)
	if !testing.expect(t, th != nil) { return }
	if testing.expect(t, meet(&m, 2), "the contender did not open") {
		ctl.began = tick_ns() // the cancel counts from the reservation, not from the meeting
		testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled)
	}
	sync.atomic_store(&stop, 1)
	thread.destroy(th)
	expect_clean(t, &slot)
}

@(private = "file")
Finish_Race :: struct {
	slot: ^Trust_Slot,
	fx: Fx,
	finalizing, attempted: u32,
	supervised: bool, // read after joining the contender
	status: Reserve_Status,
}

@(private = "file")
await_finish_race :: proc(s: ^Trust_Slot, word: ^u32) -> bool {
	end := tick_ns() + 2 * SECOND_NS
	for {
		sample := sync.atomic_load(&s.progress)
		if sync.atomic_load(word) != 0 { return true }
		if tick_ns() >= end { return false }
		slot_wait(s, sample, end, 5 * MS_TO_NS)
	}
}

@(private = "file")
pause_finalization :: proc(s: ^Trust_Slot, point: Launch_Probe) {
	race := (^Finish_Race)(s.probe_ctx)
	#partial switch point {
	case .Teardown_Drain:
		wait_past_cleanup(s)
	case .Owner_Finish:
		sync.atomic_store(&race.finalizing, 1)
		slot_notify(s)
		_ = await_finish_race(s, &race.attempted)
	}
}

@(private = "file")
contend_at_finalization :: proc(race: ^Finish_Race) {
	if !await_finish_race(race.slot, &race.finalizing) { return }
	defer {
		sync.atomic_store(&race.attempted, 1)
		slot_notify(race.slot)
	}
	race.supervised = trust_slot_reap(race.slot)
	ctl: Ctl
	h, st, opened := bind_slot(&ctl, race.slot, &race.fx, context.allocator)
	if opened != .Ok { return }
	defer release(&h)
	race.status = reserve_guarded(h, LIM)
	if race.status == .Ok { _ = native_unreserve(st) }
}

@(test)
finalization_keeps_the_retained_pid_until_the_owner_publishes_its_result :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	race := Finish_Race{slot = &slot}
	defer dispose_slot(t, &slot)
	slot.probe, slot.probe_ctx = pause_finalization, &race
	defer { slot.probe, slot.probe_ctx = nil, nil }
	// lifetime: race stays in this frame through the contender join and synchronous owner teardown.
	th := thread.create_and_start_with_poly_data(&race, contend_at_finalization)
	if !testing.expect(t, th != nil) { return }
	pid, acquired := acquire_child(&slot, &fx, .Live)
	if !testing.expect(t, acquired) {
		sync.atomic_store(&race.finalizing, 1)
		slot_notify(&slot)
		thread.destroy(th)
		return
	}
	ch := Trust_Child{state = .Prepared, fd = -1, pid = pid}
	finished := trust_teardown(&slot, &ch)
	thread.destroy(th)
	slot.probe, slot.probe_ctx = nil, nil
	testing.expect(t, !finished)
	testing.expect_value(t, sync.atomic_load(&race.attempted), u32(1))
	testing.expect(t, !race.supervised)
	testing.expect_value(t, race.status, Reserve_Status.Launch_Failed)
	testing.expect_value(t, slot.retained, pid)
	expect_disposal_counts(t, &slot, 0, 0)
	old := timing_of(&slot)
	testing.expect(t, old.return_ns > old.detect_ns + TRUST_CLEANUP_NS)
	if !expect_disposed(t, &slot, 2000) { return }
	testing.expect(t, gone(&slot, pid))
	expect_disposal_counts(t, &slot, 1, 0)

	ctl: Ctl
	h, st, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h)
	if !testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok) { return }
	newer := timing_of(&slot)
	testing.expect(t, newer.admit_ns >= old.return_ns)
	testing.expect_value(t, newer.return_ns, i64(0))
	testing.expect(t, !trust_teardown(&slot, &ch))
	testing.expect_value(t, timing_of(&slot), newer)
	testing.expect(t, native_unreserve(st))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
}

@(private = "file")
Held_Job :: struct {
	job:    ^Launch_Job,
	finish: ^u32, // atomic
}

@(private = "file")
held_worker :: proc(w: Held_Job) {
	end := tick_ns() + MEET_NS
	for sync.atomic_load(w.finish) == 0 && tick_ns() < end { _ = c_poll(nil, 0, 1) }
	sync.atomic_store(&w.job.done, 1)
}

@(test)
a_missed_teardown_join_is_recovered_by_the_supervisor :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	sync.atomic_store(&slot.busy, 1)
	sync.atomic_store(&slot.job.state, JOB_CLAIMED)
	sync.atomic_store(&slot.job.sock, -1)
	finish: u32
	defer dispose_slot(t, &slot)
	defer sync.atomic_store(&finish, 1) // runs first, so the join below it ends
	// lifetime: slot is static and finish is in this frame, which returns only
	// after the supervisor or the deferred cleanup joined the worker.
	slot.job.thread = thread.create_and_start_with_poly_data(Held_Job{job = &slot.job, finish = &finish}, held_worker)
	if !testing.expect(t, slot.job.thread != nil) { return }
	ch := Trust_Child{state = .Claimed, fd = -1, cleanup_ok = true}
	if !testing.expect(t, !trust_teardown(&slot, &ch)) { return }
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, slot.job_retained, true)
	testing.expect(t, !trust_slot_reap(&slot)) // the worker still runs
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	sync.atomic_store(&finish, 1)
	if !expect_disposed(t, &slot, 2000) { return }
	testing.expect_value(t, slot.job_retained, false)
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
}

@(private = "file")
env_ok :: proc(entries: ..cstring) -> bool {
	env: [4]cstring // the unused tail terminates the list
	copy(env[:3], entries)
	return helper_env_ok(raw_data(env[:]))
}

@(test)
helper_environment_accepts_only_the_runtime_encoding_entry :: proc(t: ^testing.T) {
	testing.expect(t, helper_env_ok(nil))
	testing.expect(t, env_ok())
	valid := [?]cstring{
		"__CF_USER_TEXT_ENCODING=0x1F5:0x0:0x0",
		"__CF_USER_TEXT_ENCODING=0xabc:0xDEF:0x9",
		"__CF_USER_TEXT_ENCODING=0x0123456789abcdef:0x0:0x0",
	}
	for entry in valid { testing.expect(t, env_ok(entry), string(entry)) }
	invalid := [?]cstring{
		"",
		"NOKO_SECRET_MARKER=1",
		"DYLD_INSERT_LIBRARIES=/nonexistent",
		"__CF_USER_TEXT_ENCODING",
		"__CF_USER_TEXT_ENCODING=",
		"__CF_USER_TEXT_ENCODINGX=0x1:0x0:0x0",
		"__CF_USER_TEXT_ENCODING=1F5:0x0:0x0",
		"__CF_USER_TEXT_ENCODING=0X1F5:0x0:0x0",
		"__CF_USER_TEXT_ENCODING=0x1G:0x0:0x0",
		"__CF_USER_TEXT_ENCODING=0x:0x0:0x0",
		"__CF_USER_TEXT_ENCODING=0x1:0x0",
		"__CF_USER_TEXT_ENCODING=0x1:0x0:0x0:0x0",
		"__CF_USER_TEXT_ENCODING=0x1;0x0:0x0",
		"__CF_USER_TEXT_ENCODING=0x0123456789abcdef0:0x0:0x0",
		"__CF_USER_TEXT_ENCODING=0x1:0x0:0x0 ",
		"__CF_USER_TEXT_ENCODING=0x1:0x0:0x0\n",
	}
	for entry in invalid { testing.expect(t, !env_ok(entry), string(entry)) }
	good := cstring("__CF_USER_TEXT_ENCODING=0x1F5:0x0:0x0")
	testing.expect(t, !env_ok(good, good))
	testing.expect(t, !env_ok(good, "NOKO_SECRET_MARKER=1"))
	testing.expect(t, !env_ok(good, "DYLD_INSERT_LIBRARIES=/nonexistent"))
}

// False, having touched and supervised nothing, when no child was forked.
@(private = "file")
retained_at_deadline_case :: proc(t: ^testing.T, slot: ^Trust_Slot, fx: ^Fx, probes: ^int) -> bool {
	pid := acquire_child(slot, fx, .Live) or_return
	// The exact wait precedes the signal, so an expired deadline always retains.
	testing.expect(t, !slot_drain_live(slot, 0))
	testing.expect_value(t, slot.retained, pid)
	testing.expect_value(t, slot.signaled, pid)
	testing.expect_value(t, slot.live, c.int(0))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect(t, !slot_try_free(slot))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	testing.expect_value(t, probe_slot(slot, 2 * SECOND_NS, counted_reap, probes), Verdict.Free)
	testing.expect(t, gone(slot, pid))
	testing.expect_value(t, slot.retained, c.int(0))
	testing.expect_value(t, slot.signaled, c.int(0))
	testing.expect_value(t, slot.kill_calls, 1)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(0))
	return true
}

@(private = "file")
live_retained_case :: proc(t: ^testing.T, slot: ^Trust_Slot, fx: ^Fx, probes: ^int) -> bool {
	pid := acquire_child(slot, fx, .Retained) or_return
	// The first supervision finds it live, signals it and keeps everything.
	testing.expect(t, !counted_reap(probes, slot))
	testing.expect_value(t, slot.retained, pid)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	testing.expect_value(t, probe_slot(slot, 2 * SECOND_NS, counted_reap, probes), Verdict.Free)
	testing.expect(t, gone(slot, pid))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	return true
}

@(test)
a_child_retained_at_the_deadline_latches_and_is_reaped_later :: proc(t: ^testing.T) {
	fx: Fx
	@(static) slot: Trust_Slot
	defer dispose_slot(t, &slot)
	probes: int
	testing.expect(t, retained_at_deadline_case(t, &slot, &fx, &probes), "no stand-in child")
}

@(test)
a_live_retained_child_keeps_the_slot_until_its_reap :: proc(t: ^testing.T) {
	fx: Fx
	@(static) slot: Trust_Slot
	defer dispose_slot(t, &slot)
	probes: int
	testing.expect(t, live_retained_case(t, &slot, &fx, &probes), "no stand-in child")
}

@(test)
a_refused_fork_publishes_and_supervises_nothing :: proc(t: ^testing.T) {
	fx := Fx{fail = true}
	@(static) slots: [2]Trust_Slot
	for run, i in ([?]proc(t: ^testing.T, slot: ^Trust_Slot, fx: ^Fx, probes: ^int) -> bool{retained_at_deadline_case, live_retained_case}) {
		slot := &slots[i]
		defer dispose_slot(t, slot)
		probes: int
		testing.expect(t, !run(t, slot, &fx, &probes))
		testing.expect_value(t, probes, 0)
		testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
		testing.expect_value(t, slot.live, c.int(0))
		testing.expect_value(t, slot.retained, c.int(0))
		testing.expect_value(t, sync.atomic_load(&slot.violation), u32(0))
		testing.expect(t, slot.timing.kill_ns == 0 && slot.timing.reap_ns == 0) // no signal and no reap
	}
	testing.expect_value(t, sync.atomic_load(&fx.launches), 2)
}

// Busy with nothing to supervise is reported at once and left as it is.
@(test)
a_busy_slot_that_owns_nothing_is_reported_at_once :: proc(t: ^testing.T) {
	slot: Trust_Slot
	sync.atomic_store(&slot.busy, 1)
	probes: int
	testing.expect_value(t, probe_slot(&slot, 30 * SECOND_NS, counted_reap, &probes), Verdict.Invalid)
	testing.expect_value(t, probes, 1)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
}

@(test)
a_lost_retained_child_poisons_and_latches :: proc(t: ^testing.T) {
	// PID 1 is not our child, so the exact wait reports ECHILD and sends nothing.
	slot: Trust_Slot
	sync.atomic_store(&slot.busy, 1)
	slot.retained = 1
	testing.expect(t, !trust_slot_reap(&slot))
	testing.expect_value(t, slot.retained, c.int(0))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
}

// How a lost child meets the job its owner gave up on.
@(private = "file")
Loss :: enum u8 {
	Before_Finish_Then_Supervise, // the worker finishes after the loss
	Before_Finish_Then_Reserve,   // and a later refused reservation services it
	After_Finish,                 // the worker had finished when the loss showed
}

@(private = "file")
await_worker :: proc(slot: ^Trust_Slot, bound_ns: i64) -> bool {
	end := tick_ns() + bound_ns
	for {
		sample := sync.atomic_load(&slot.progress)
		if sync.atomic_load(&slot.job.done) != 0 { return true }
		if tick_ns() >= end { return false }
		slot_wait(slot, sample, end, 5 * MS_TO_NS)
	}
}

// The synthetic lost PID. It is no child of this process.
@(private = "file")
LOST_PID :: c.int(1)

// Where PID 1 may stand in for the child of an abandoned launch without hiding a
// real one: the owner gave up a job the worker has not handed back, both PID
// fields are empty, ownership is not lost and this launch recorded its exact
// reap. Admission resets the timing and an idle drain records no reap, so a zero
// reap_ns is no evidence. It waits and signals nothing. Caller holds slot.mu.
@(private = "file")
sentinel_ready_locked :: proc(slot: ^Trust_Slot, child: c.int) -> bool {
	return child > 0 && slot.live == 0 && slot.retained == 0 && sync.atomic_load(&slot.poisoned) == 0 &&
		slot.job_retained && sync.atomic_load(&slot.job.state) != JOB_IDLE && slot.timing.reap_ns > 0
}

@(private = "file")
sentinel_ready :: proc(slot: ^Trust_Slot, child: c.int) -> bool {
	sync.mutex_lock(&slot.mu)
	defer sync.mutex_unlock(&slot.mu)
	return sentinel_ready_locked(slot, child)
}

// Checks and installs in one critical section, so a worker transition between an
// earlier check and this write cannot be overwritten.
@(private = "file")
install_lost_sentinel :: proc(slot: ^Trust_Slot, child: c.int) -> bool {
	sync.mutex_lock(&slot.mu)
	defer sync.mutex_unlock(&slot.mu)
	if !sentinel_ready_locked(slot, child) { return false }
	slot.retained = LOST_PID
	return true
}

// The repeat probe: only on a latched loss with the job handed back and no PID.
@(private = "file")
install_repeat_sentinel :: proc(slot: ^Trust_Slot) -> bool {
	sync.mutex_lock(&slot.mu)
	defer sync.mutex_unlock(&slot.mu)
	if slot.live != 0 || slot.retained != 0 || sync.atomic_load(&slot.poisoned) == 0 || sync.atomic_load(&slot.job.state) != JOB_IDLE { return false }
	slot.retained = LOST_PID
	return true
}

// Clears only what the repeat probe installed.
@(private = "file")
clear_repeat_sentinel :: proc(slot: ^Trust_Slot) {
	sync.mutex_lock(&slot.mu)
	defer sync.mutex_unlock(&slot.mu)
	if slot.retained == LOST_PID { slot.retained = 0 }
}

@(private = "file")
retained_of :: proc(slot: ^Trust_Slot) -> c.int {
	sync.mutex_lock(&slot.mu)
	defer sync.mutex_unlock(&slot.mu)
	return slot.retained
}

@(private = "file")
open_fd :: proc(fd: c.int) -> bool { return c_fcntl(fd, F_GETFD, 0) >= 0 }

@(private = "file")
lost_job_case :: proc(t: ^testing.T, slot: ^Trust_Slot, fx: ^Fx, loss: Loss) {
	sync.atomic_store(&slot.job.held[.After_Spawn], 1)
	ctl := Ctl{cancel_spawned = slot}
	h, _, ok := open_slot(t, &ctl, slot, fx)
	if !ok { return }
	defer release(&h)
	// The worker is held with its socket, so the cancelled owner misses its
	// bound and leaves the job behind. Its child is drained first.
	if !testing.expect_value(t, reserve(h, LIM), Reserve_Status.Cancelled) { return }
	fd := sync.atomic_load(&slot.job.sock)
	if !testing.expect(t, fd >= 0 && open_fd(fd), "the held worker owns no socket") { return }
	// The abandoning drain must have reaped the child itself. A diagnostic wait
	// here would consume that reap. A miss returns with every owner in place for
	// the deferred release and disposal.
	if !testing.expect(t, sentinel_ready(slot, ctl.spawned_pid), "the cancelled owner did not reap its child") { return }
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	if loss == .After_Finish {
		sync.atomic_store(&slot.job.held[.After_Spawn], 0)
		if !testing.expect(t, await_worker(slot, SECOND_NS)) { return }
	}

	// PID 1 is not our child: the exact wait reports ECHILD and signals nothing.
	if !testing.expect(t, install_lost_sentinel(slot, ctl.spawned_pid), "a real owner would be overwritten") { return }
	testing.expect(t, !trust_slot_reap(slot))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))
	testing.expect_value(t, retained_of(slot), c.int(0))

	if loss != .After_Finish {
		// An active worker is never taken.
		testing.expect(t, sync.atomic_load(&slot.job.state) != JOB_IDLE)
		testing.expect(t, open_fd(fd))
		sync.atomic_store(&slot.job.held[.After_Spawn], 0)
		if !testing.expect(t, await_worker(slot, SECOND_NS)) { return }
	}

	if loss == .Before_Finish_Then_Reserve {
		later_ctl: Ctl
		later, _, opened := open_slot(t, &later_ctl, slot, fx)
		if !opened { return }
		testing.expect_value(t, reserve(later, LIM), Reserve_Status.Launch_Failed)
		release(&later)
	} else if loss == .Before_Finish_Then_Supervise {
		testing.expect(t, !trust_slot_reap(slot))
	}

	// Joined and closed once: the job is idle and the descriptor is free.
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
	testing.expect(t, slot.job.thread == nil)
	testing.expect(t, !open_fd(fd))
	// Whoever takes the number next keeps it through a second supervision.
	next := c_fcntl(0, F_DUPFD_CLOEXEC, fd)
	if !testing.expect_value(t, next, fd) {
		if next >= 0 { _ = c_close(next) }
		return
	}
	defer _ = c_close(next)

	// A lost PID is never waited again: a wait would report ECHILD and clear it.
	if !testing.expect(t, install_repeat_sentinel(slot), "the job is not handed back after a loss") { return }
	testing.expect(t, !trust_slot_reap(slot))
	testing.expect_value(t, retained_of(slot), LOST_PID)
	clear_repeat_sentinel(slot)
	testing.expect(t, open_fd(next))
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))

	// No admission afterwards.
	launches := sync.atomic_load(&fx.launches)
	again_ctl: Ctl
	again, _, opened := open_slot(t, &again_ctl, slot, fx)
	if !opened { return }
	testing.expect_value(t, reserve(again, LIM), Reserve_Status.Launch_Failed)
	release(&again)
	testing.expect_value(t, sync.atomic_load(&fx.launches), launches)
}

// No process stands behind these slots. Every refusal leaves the owners as they
// were, records no signal or reap, and the retained identity is still disposed of
// by its own exact wait.
@(test)
a_lost_sentinel_never_replaces_a_real_owner :: proc(t: ^testing.T) {
	Miss :: enum u8 {None, Retained_Child, Live_Child, No_Reap, No_Child_Seen, Poisoned, Idle_Job, Owned_Job}
	for miss in Miss {
		slot: Trust_Slot
		sync.atomic_store(&slot.busy, 1)
		sync.atomic_store(&slot.job.state, JOB_STARTING)
		slot.job_retained, slot.timing.reap_ns = true, 7
		child := SCRIPTED_PID
		switch miss {
		case .None:
		case .Retained_Child: slot.retained = SCRIPTED_PID
		case .Live_Child:     slot.live = SCRIPTED_PID
		case .No_Reap:        slot.timing.reap_ns = 0
		case .No_Child_Seen:  child = 0
		case .Poisoned:       sync.atomic_store(&slot.poisoned, 1)
		case .Idle_Job:       sync.atomic_store(&slot.job.state, JOB_IDLE)
		case .Owned_Job:      slot.job_retained = false
		}
		live, retained, reap_ns := slot.live, slot.retained, slot.timing.reap_ns
		want := miss == .None
		testing.expect_value(t, sentinel_ready(&slot, child), want)
		testing.expect_value(t, install_lost_sentinel(&slot, child), want)
		testing.expect_value(t, slot.live, live)
		testing.expect_value(t, slot.retained, LOST_PID if want else retained)
		testing.expect_value(t, slot.timing.reap_ns, reap_ns)
		testing.expect_value(t, slot.timing.kill_ns, i64(0))
		if miss == .Retained_Child {
			sync.atomic_store(&slot.job.state, JOB_IDLE)
			slot.job_retained = false
			script := [1]Wait_Outcome{.Exact}
			r := Dispose_Record{script = script[:], pids = {SCRIPTED_PID, SCRIPTED_PID}}
			testing.expect(t, dispose_with(&slot, scripted_ops(&r)))
			testing.expect_value(t, r.waits, 1)
			testing.expect_value(t, r.kills, 0)
			testing.expect(t, !r.bad)
			testing.expect_value(t, slot.retained, c.int(0))
			testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
		}
	}
	Repeat :: enum u8 {None, Retained_Child, Live_Child, Not_Poisoned, Busy_Job}
	for miss in Repeat {
		slot: Trust_Slot
		sync.atomic_store(&slot.poisoned, 1)
		switch miss {
		case .None:
		case .Retained_Child: slot.retained = SCRIPTED_PID
		case .Live_Child:     slot.live = SCRIPTED_PID
		case .Not_Poisoned:   sync.atomic_store(&slot.poisoned, 0)
		case .Busy_Job:       sync.atomic_store(&slot.job.state, JOB_STARTING)
		}
		retained := slot.retained
		want := miss == .None
		testing.expect_value(t, install_repeat_sentinel(&slot), want)
		testing.expect_value(t, slot.retained, LOST_PID if want else retained)
		clear_repeat_sentinel(&slot)
		testing.expect_value(t, slot.retained, c.int(0) if want else retained)
	}
}

@(test)
a_lost_child_still_releases_the_job_its_owner_left :: proc(t: ^testing.T) {
	@(static) slots: [len(Loss)]Trust_Slot
	for loss in Loss {
		slot := &slots[int(loss)]
		fx: Fx
		defer dispose_slot(t, slot)
		lost_job_case(t, slot, &fx, loss)
	}
}

// Witness replay. The gate passes the directory of freshly generated ITF
// traces. Without it the test is not built, so it never passes vacuously.
SLOT_TRACE_DIR :: #config(SLOT_TRACE_DIR, "")

when SLOT_TRACE_DIR != "" {

	@(private = "file")
	replay_step :: proc(t: ^testing.T, obs: json.Object, seen: ^map[string]bool, where_: string) {
		flag :: proc(o: json.Object, name: string) -> bool { return bool(o[name].(json.Boolean)) }
		text :: proc(o: json.Object, name: string) -> string { return string(o[name].(json.String)) }
		got: string
		switch text(obs, "kind") {
		case "none":
			return
		case "drain":
			reap := Reap.Live
			switch text(obs, "reap") {
			case "Reaped": reap = .Reaped
			case "Lost":   reap = .Lost
			}
			pid := c.int(1) if flag(obs, "pid") else 0
			got = fmt.tprint(drain_decide(pid, reap, flag(obs, "expired")))
		case "detect":
			got = fmt.tprint(detect_decide(i64(1) if flag(obs, "latched") else 0))
		case "claim":
			got = fmt.tprint(claim_decide(flag(obs, "idle"), flag(obs, "require"), flag(obs, "retained"), flag(obs, "done")))
		case "free":
			free := free_decide(c.int(1) if flag(obs, "retained") else 0, c.int(1) if flag(obs, "live") else 0,
				flag(obs, "jobRetained"), flag(obs, "poisoned"), flag(obs, "idle"))
			got = "Free" if free else "Held"
		case:
			testing.expect(t, false, where_)
			return
		}
		testing.expect(t, got == text(obs, "out"), strings.concatenate({"witness mismatch ", where_, " got ", got}, context.temp_allocator))
		// The parsed trace is destroyed after each witness, so the key is a copy.
		seen[strings.clone(text(obs, "out"), context.temp_allocator)] = true
	}

	@(test)
	slot_witnesses_replay_through_production :: proc(t: ^testing.T) {
		seen := make(map[string]bool)
		defer delete(seen)
		for name in ([?]string{"dual_drain_run", "active_supervise_run", "teardown_miss_run", "echild_run", "retained_pid_reap_run", "retained_pid_lost_run", "lost_job_claim_run"}) {
			path := strings.concatenate({SLOT_TRACE_DIR, "/", name, ".itf.json"}, context.temp_allocator)
			data, read_err := os.read_entire_file(path, context.allocator)
			defer delete(data)
			if !testing.expect(t, read_err == nil, path) { continue }
			value, parse_err := json.parse(data)
			defer json.destroy_value(value)
			if !testing.expect(t, parse_err == .None, path) { continue }
			states := value.(json.Object)["states"].(json.Array)
			testing.expect(t, len(states) > 1, path)
			for state, i in states {
				replay_step(t, state.(json.Object)["obs"].(json.Object), &seen, fmt.tprintf("%s step %d", name, i))
			}
		}
		for outcome in ([?]string{"Idle", "Reaped", "Poison", "Retain", "Wait", "Claim", "Refuse", "Free", "Held", "Latch", "Keep"}) {
			testing.expect(t, seen[outcome], outcome)
		}
		// The gate runs this once with every other test and requires this line.
		log.info("slot witness replay completed")
	}
}

@(test)
startup_frames_reject_every_malformed_form ::proc(t: ^testing.T) {
	nonce := [16]u8{1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}
	f := startup_frame(STARTUP_CHALLENGE, 4242, 77, nonce[:])
	pid, gen, got, ok := startup_parse(f[:], STARTUP_CHALLENGE)
	testing.expect(t, ok && pid == 4242 && gen == 77 && got == nonce)

	_, _, _, wrong_kind := startup_parse(f[:], STARTUP_ACK)
	testing.expect(t, !wrong_kind)
	_, _, _, short := startup_parse(f[:STARTUP_BYTES - 1], STARTUP_CHALLENGE)
	testing.expect(t, !short)
	bad := f
	bad[0] ~= 1
	_, _, _, magic := startup_parse(bad[:], STARTUP_CHALLENGE)
	testing.expect(t, !magic)
	bad = f
	bad[4] += 1
	_, _, _, version := startup_parse(bad[:], STARTUP_CHALLENGE)
	testing.expect(t, !version)
	zero := startup_frame(STARTUP_CHALLENGE, 4242, 0, nonce[:])
	_, _, _, no_gen := startup_parse(zero[:], STARTUP_CHALLENGE)
	testing.expect(t, !no_gen) // generation zero never authorizes
}

@(test)
startup_frames_reject_oversize_and_unrelated_bytes :: proc(t: ^testing.T) {
	nonce := [16]u8{9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9}
	f := startup_frame(STARTUP_ACK, 31, 5, nonce[:])
	long := make([]u8, STARTUP_BYTES + 1)
	defer delete(long)
	copy(long, f[:])
	_, _, _, extra := startup_parse(long, STARTUP_ACK) // a stale or extra byte is never ignored
	testing.expect(t, !extra)
	_, _, _, empty := startup_parse(nil, STARTUP_ACK)
	testing.expect(t, !empty)
	junk := make([]u8, STARTUP_BYTES)
	defer delete(junk)
	for i in 0 ..< len(junk) { junk[i] = 0xA5 }
	_, _, _, noise := startup_parse(junk, STARTUP_ACK)
	testing.expect(t, !noise)
	pid, gen, got, ok := startup_parse(f[:], STARTUP_ACK)
	testing.expect(t, ok && pid == 31 && gen == 5 && got == nonce)
}

@(test)
public_reserve_is_open_in_a_product_build :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	fx: Fx
	defer dispose_slot(t, &slot)
	ctl: Ctl
	h, _, ok := open_slot(t, &ctl, &slot, &fx)
	if !ok { return }
	defer release(&h) // nothing is left after the release below
	if !testing.expect_value(t, reserve(h, LIM), Reserve_Status.Ok) { return }
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	release(&h)
	expect_disposed(t, &slot, 1000)
}
