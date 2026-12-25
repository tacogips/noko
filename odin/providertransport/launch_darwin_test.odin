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
// Only the witness replay uses these, and only when traces are passed in.
@(require) import "core:encoding/json"
@(require) import "core:fmt"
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
		for {
			_ = c_poll(nil, 0, 1000) // a stalled stand-in until it is killed
		}
	}
	return pid, true
}

@(private = "file")
Ctl :: struct {
	cancel_after_ns: i64, // zero for never
	began:           i64,
	h:               Handle,
	reentered:       Reserve_Status,
	probe_reserve:   bool,
	cancel_spawned:  ^Trust_Slot, // cancels once this slot owns a child
}

@(private = "file")
c_cancelled :: proc(ctx: rawptr) -> bool {
	cx := (^Ctl)(ctx)
	if s := cx.cancel_spawned; s != nil {
		sync.mutex_lock(&s.mu)
		defer sync.mutex_unlock(&s.mu)
		if s.live != 0 { return true }
	}
	return cx.cancel_after_ns > 0 && tick_ns() - cx.began >= cx.cancel_after_ns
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

@(private = "file")
open_slot :: proc(t: ^testing.T, ctl: ^Ctl, slot: ^Trust_Slot, fx: ^Fx) -> (Handle, ^State) {
	ctl.began = tick_ns()
	h, status := open(.OpenAi, "", Control{ctx = ctl, cancelled = c_cancelled, revoked = c_revoked, now_ms = c_now, end_ms = 120_000})
	testing.expect_value(t, status, Open_Status.Ok)
	st := state_of(rawptr(h))
	st.native.slot = slot
	st.native.launch = seam
	st.native.launch_ctx = fx
	ctl.h = h
	return h, st
}

@(private = "file")
gone :: proc(pid: c.int) -> bool {
	status: c.int
	return c_waitpid(pid, &status, WNOHANG) == -1 // exact PID already reaped
}

@(private = "file")
supervise_until_free :: proc(slot: ^Trust_Slot, limit_ms: int) -> bool {
	for _ in 0 ..< limit_ms {
		if trust_slot_reap(slot) { return true }
		_ = c_poll(nil, 0, 1)
	}
	return false
}

@(test)
reserve_prepares_and_the_dial_only_claims :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_READY)
	pid := slot.live
	testing.expect(t, pid > 0 && st.native.reservation.gen != 0)

	// A second reservation of the same session and a second claim are refused.
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Already_Reserved)
	testing.expect_value(t, native_prepare(st, LIM), Op.Ok)
	testing.expect_value(t, native_prepare(st, LIM), Op.Failed)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1) // the claim spawned nothing
	testing.expect(t, st.native.trust.state == .Prepared && st.native.trust.pid == pid)

	native_close(st)
	testing.expect(t, gone(pid))
	testing.expect_value(t, slot.busy, u32(0))
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
	testing.expect(t, !st.facts.cleanup_failed)
}

@(test)
claim_needs_matching_or_tighter_limits :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok)
	longer := LIM
	longer.idle += time.Nanosecond
	testing.expect_value(t, native_prepare(st, longer), Op.Failed)
	tighter := LIM
	tighter.request -= time.Nanosecond
	testing.expect_value(t, native_prepare(st, tighter), Op.Ok)
}

@(test)
unsafe_limits_are_refused_before_any_launch :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, _ := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, {connect = 11 * time.Second, request = time.Second, idle = time.Second}), Reserve_Status.Invalid_Limits)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0)
	testing.expect_value(t, slot.busy, u32(0))
}

@(test)
one_slot_admits_one_reservation_and_a_failed_launch_frees_it :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl_a, ctl_b: Ctl
	a, sa := open_slot(t, &ctl_a, &slot, &fx)
	b, _ := open_slot(t, &ctl_b, &slot, &fx)
	defer release(&a)
	defer release(&b)
	testing.expect_value(t, reserve_guarded(a, LIM), Reserve_Status.Ok)
	testing.expect_value(t, reserve_guarded(b, LIM), Reserve_Status.Launch_Failed)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	testing.expect(t, native_unreserve(sa))
	testing.expect_value(t, slot.busy, u32(0))

	fx.fail = true
	testing.expect_value(t, reserve_guarded(b, LIM), Reserve_Status.Launch_Failed)
	testing.expect_value(t, slot.busy, u32(0)) // nothing outstanding after the failure
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE)
}

@(test)
an_unused_reservation_expires_by_itself :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok)
	pid := slot.live
	sync.atomic_store(&slot.job.expire_ns, tick_ns() + 30 * MS_TO_NS) // the worker re-reads it every slice
	for _ in 0 ..< 500 {
		if sync.atomic_load(&slot.job.done) != 0 { break }
		_ = c_poll(nil, 0, 2)
	}
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_ENDED)
	testing.expect(t, gone(pid))
	testing.expect_value(t, native_prepare(st, LIM), Op.Failed) // a late claim cannot win
	testing.expect(t, reservation_drop(st))
	testing.expect_value(t, slot.busy, u32(0))
}

@(test)
release_drains_within_the_cleanup_budget :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok)
	pid := slot.live
	testing.expect(t, native_unreserve(st))
	testing.expect(t, slot.timing.return_ns - slot.timing.detect_ns <= TRUST_CLEANUP_NS)
	testing.expect(t, slot.timing.reap_ns >= slot.timing.kill_ns && slot.timing.kill_ns >= slot.timing.detect_ns)
	testing.expect(t, gone(pid))
	testing.expect_value(t, slot.busy, u32(0))
	testing.expect(t, !native_unreserve(st)) // a second release finds nothing
}

@(test)
stop_before_the_pid_exists_misses_the_bound_and_stays_supervised :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS}
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	slot.barrier_ms[.Before_Spawn] = 400 // a controlled stand-in for a blocked spawn
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled)
	span := slot.timing.return_ns - slot.timing.detect_ns
	testing.expect(t, span >= TRUST_CLEANUP_NS && span < TRUST_CLEANUP_NS + 100 * MS_TO_NS)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1)) // a miss is never success
	testing.expect(t, st.facts.cleanup_failed)
	testing.expect_value(t, slot.busy, u32(1)) // the slot keeps the worker
	testing.expect(t, !trust_slot_reap(&slot))
	testing.expect(t, supervise_until_free(&slot, 2000))
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0) // a late worker never spawns
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
}

@(test)
stop_after_the_pid_exists_reaps_it_even_when_the_worker_is_blocked :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS}
	h, _ := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	slot.barrier_ms[.After_Spawn] = 400
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	testing.expect(t, slot.timing.reap_ns > 0 && slot.timing.reap_ns - slot.timing.detect_ns <= TRUST_CLEANUP_NS)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1)) // the worker missed the bound
	testing.expect_value(t, slot.live, c.int(0))
	testing.expect(t, supervise_until_free(&slot, 2000))
}

@(test)
a_prompt_stop_during_startup_drains_cleanly :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS}
	h, _ := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	slot.barrier_ms[.After_Spawn] = 60 // shorter than the budget
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled)
	testing.expect(t, slot.timing.return_ns - slot.timing.detect_ns <= TRUST_CLEANUP_NS + 20 * MS_TO_NS)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(0))
	testing.expect_value(t, slot.busy, u32(0))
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

@(test)
a_guard_expiry_keeps_its_detection_through_a_later_release :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok)
	pid := slot.live
	sync.atomic_store(&slot.job.expire_ns, tick_ns() + 30 * MS_TO_NS)
	for _ in 0 ..< 500 {
		if sync.atomic_load(&slot.job.done) != 0 { break }
		_ = c_poll(nil, 0, 2)
	}
	if !testing.expect(t, sync.atomic_load(&slot.job.done) != 0, "the guard did not finish") { return }
	sync.mutex_lock(&slot.mu)
	worker := slot.timing
	sync.mutex_unlock(&slot.mu)
	testing.expect(t, native_unreserve(st))
	expect_drain_order(t, slot.timing)
	testing.expect_value(t, slot.timing.detect_ns, worker.detect_ns)
	testing.expect_value(t, slot.timing.invalidate_ns, worker.invalidate_ns)
	testing.expect(t, slot.timing.worker_done_ns >= slot.timing.detect_ns)
	testing.expect(t, slot.timing.return_ns >= slot.timing.detect_ns)
	testing.expect(t, gone(pid))
	expect_clean(t, &slot)
}

@(test)
a_startup_failure_keeps_the_worker_detection :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	// The stand-in closes its channel end and stays alive, so the exchange fails
	// with a live child and the owner only learns of it from the finished worker.
	st.native.reservation.seam_exchange = true
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Launch_Failed)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	tm := slot.timing
	expect_drain_order(t, tm)
	// An owner detection would be later than the finished worker.
	testing.expect(t, tm.detect_ns <= tm.worker_done_ns)
	testing.expect(t, tm.invalidate_ns <= tm.worker_done_ns)
	testing.expect(t, tm.return_ns >= tm.worker_done_ns)
	testing.expect(t, tm.return_ns - tm.detect_ns <= TRUST_CLEANUP_NS)
	expect_clean(t, &slot)
}

@(test)
an_owner_stop_keeps_its_detection_through_the_worker_drain :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl := Ctl{cancel_spawned = &slot}
	h, _ := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	slot.barrier_ms[.After_Spawn] = 60 // the worker detects only after the owner drained
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled)
	tm := slot.timing
	expect_drain_order(t, tm)
	testing.expect(t, tm.invalidate_ns <= tm.kill_ns)
	testing.expect(t, tm.reap_ns <= tm.worker_done_ns)
	testing.expect(t, tm.return_ns >= tm.worker_done_ns)
	testing.expect(t, tm.return_ns - tm.detect_ns <= TRUST_CLEANUP_NS)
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
	slot: Trust_Slot
	slot.busy = 1
	slot.retained = 1
	testing.expect(t, !trust_slot_reap(&slot))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))
	testing.expect(t, !trust_slot_reap(&slot))
	testing.expect_value(t, slot.busy, u32(1))
	ch: Trust_Child
	trust_child_init(&ch)
	testing.expect_value(t, trust_prepare(&slot, &ch, nil, nil), Op.Failed)
	fx: Fx
	ctl: Ctl
	h, _ := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Launch_Failed)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 0)
}

@(test)
reentry_from_a_control_callback_is_refused :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl := Ctl{probe_reserve = true}
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	_ = st
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok)
	testing.expect_value(t, ctl.reentered, Reserve_Status.Reentry)
	testing.expect(t, st.facts.reentry)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
}

@(private = "file")
Racer :: struct {
	slot:     ^Trust_Slot,
	fx:       ^Fx,
	status:   Reserve_Status,
	finished: ^int, // atomic count of contenders past their reserve call
}

@(private = "file")
race :: proc(th: ^thread.Thread) {
	r := (^Racer)(th.data)
	ctl: Ctl
	h, status := open(.OpenAi, "", Control{ctx = &ctl, cancelled = c_cancelled, revoked = c_revoked, now_ms = c_now, end_ms = 120_000})
	if status != .Ok { return }
	st := state_of(rawptr(h))
	st.native.slot = r.slot
	st.native.launch = seam
	st.native.launch_ctx = r.fx
	r.status = reserve_guarded(h, LIM)
	// Hold the reservation until every contender has finished, then release.
	sync.atomic_add(r.finished, 1)
	for sync.atomic_load(r.finished) < 4 { _ = c_poll(nil, 0, 1) }
	release(&h)
}

@(test)
simultaneous_reservations_admit_exactly_one :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	racers: [4]Racer
	threads: [4]^thread.Thread
	finished: int
	for i in 0 ..< len(racers) {
		racers[i] = Racer{slot = &slot, fx = &fx, status = .Unsupported, finished = &finished}
		threads[i] = thread.create(race)
		threads[i].data = &racers[i]
		thread.start(threads[i])
	}
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	won := 0
	for r in racers {
		if r.status == .Ok { won += 1 }
	}
	testing.expect_value(t, won, 1)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	expect_clean(t, &slot)
}

// Nothing outstanding and nothing latched.
@(private = "file")
expect_clean :: proc(t: ^testing.T, slot: ^Trust_Slot, loc := #caller_location) {
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(0), loc = loc)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(0), loc = loc)
	testing.expect_value(t, slot.live, c.int(0), loc = loc)
	testing.expect_value(t, slot.retained, c.int(0), loc = loc)
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_IDLE, loc = loc)
	testing.expect_value(t, slot.job_retained, false, loc = loc)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0), loc = loc)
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
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, st := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	st.native.launch = exit_seam
	st.native.reservation.seam_exchange = true
	began := tick_ns()
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Launch_Failed)
	testing.expect(t, tick_ns() - began < 2 * SECOND_NS, "the parent still held the child end")
	expect_clean(t, &slot)
}

@(test)
release_racing_the_guard_drains_exactly_once :: proc(t: ^testing.T) {
	fx: Fx
	for i in 0 ..< 48 {
		slot: Trust_Slot
		ctl: Ctl
		h, st := open_slot(t, &ctl, &slot, &fx)
		testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Ok)
		// The guard expires around the time the owner releases.
		sync.atomic_store(&slot.job.expire_ns, tick_ns() + i64(i % 8) * MS_TO_NS)
		_ = c_poll(nil, 0, c.int(i % 7))
		testing.expect(t, native_unreserve(st))
		expect_clean(t, &slot)
		release(&h)
	}
	for _ in 0 ..< 8 { // the worker fails after the spawn and drains by itself
		slot: Trust_Slot
		ctl: Ctl
		h, st := open_slot(t, &ctl, &slot, &fx)
		st.native.launch = exit_seam
		st.native.reservation.seam_exchange = true
		testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Launch_Failed)
		expect_clean(t, &slot)
		release(&h)
	}
}

@(private = "file")
Drainer :: struct {
	slot:    ^Trust_Slot,
	arrived: ^int, // atomic
	ok:      bool,
}

@(private = "file")
drain_together :: proc(th: ^thread.Thread) {
	d := (^Drainer)(th.data)
	sync.atomic_add(d.arrived, 1)
	for sync.atomic_load(d.arrived) < 2 {}
	d.ok = slot_drain_live(d.slot, tick_ns() + 2 * SECOND_NS)
}

@(test)
two_drainers_of_one_child_never_poison_the_slot :: proc(t: ^testing.T) {
	fx: Fx
	for _ in 0 ..< 64 {
		slot: Trust_Slot
		pid, ok := seam(&fx, -1, -1)
		testing.expect(t, ok)
		slot.busy = 1
		slot.live = pid
		arrived: int
		drainers: [2]Drainer
		threads: [2]^thread.Thread
		for i in 0 ..< len(drainers) {
			drainers[i] = Drainer{slot = &slot, arrived = &arrived}
			threads[i] = thread.create(drain_together)
			threads[i].data = &drainers[i]
			thread.start(threads[i])
		}
		for th in threads {
			thread.join(th)
			thread.destroy(th)
		}
		testing.expect(t, drainers[0].ok && drainers[1].ok)
		testing.expect(t, slot_try_free(&slot))
		expect_clean(t, &slot)
	}
}

@(test)
a_lost_live_child_poisons_the_slot :: proc(t: ^testing.T) {
	// PID 1 is not our child, so the exact wait reports ECHILD and sends nothing.
	slot: Trust_Slot
	slot.busy = 1
	slot.live = 1
	testing.expect(t, !slot_drain_live(&slot, tick_ns() + TRUST_CLEANUP_NS))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, slot.live, c.int(0))
	testing.expect(t, !slot_try_free(&slot))
	testing.expect_value(t, slot.busy, u32(1))
}

@(test)
an_aborted_job_stays_with_its_active_owner :: proc(t: ^testing.T) {
	slot: Trust_Slot
	slot.busy = 1
	slot.job.state = JOB_ENDED
	slot.job.abort = 1
	slot.job.done = 1
	slot.job.sock = -1
	testing.expect(t, !trust_slot_reap(&slot)) // the owner has not given it up
	testing.expect_value(t, sync.atomic_load(&slot.job.state), JOB_ENDED)
	testing.expect_value(t, slot.busy, u32(1))
	testing.expect(t, job_release(&slot, tick_ns()))
	testing.expect(t, slot_try_free(&slot))
	expect_clean(t, &slot)
}

@(private = "file")
Contender :: struct {
	slot:     ^Trust_Slot,
	launches: ^int, // the owner's launch count, atomic
	fx:       Fx,
	stop:     u32, // atomic
}

@(private = "file")
contend :: proc(th: ^thread.Thread) {
	x := (^Contender)(th.data)
	ctl: Ctl
	h, status := open(.OpenAi, "", Control{ctx = &ctl, cancelled = c_cancelled, revoked = c_revoked, now_ms = c_now, end_ms = 120_000})
	if status != .Ok { return }
	defer release(&h)
	st := state_of(rawptr(h))
	st.native.slot = x.slot
	st.native.launch = seam
	st.native.launch_ctx = &x.fx
	for sync.atomic_load(&x.stop) == 0 {
		if sync.atomic_load(x.launches) > 0 {
			_ = trust_slot_reap(x.slot)
			if reserve_guarded(h, LIM) == .Ok { _ = native_unreserve(st) }
		}
		_ = c_poll(nil, 0, 1)
	}
}

@(test)
contenders_during_an_owner_drain_take_nothing :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx: Fx
	ctl := Ctl{cancel_after_ns = 30 * MS_TO_NS}
	h, _ := open_slot(t, &ctl, &slot, &fx)
	defer release(&h)
	slot.barrier_ms[.After_Spawn] = 60
	x := Contender{slot = &slot, launches = &fx.launches}
	th := thread.create(contend)
	th.data = &x
	thread.start(th)
	testing.expect_value(t, reserve_guarded(h, LIM), Reserve_Status.Cancelled)
	sync.atomic_store(&x.stop, 1)
	thread.join(th)
	thread.destroy(th)
	expect_clean(t, &slot)
}

@(private = "file")
Held_Worker :: struct {
	job:    ^Launch_Job,
	finish: u32, // atomic
}

@(private = "file")
held_worker :: proc(th: ^thread.Thread) {
	w := (^Held_Worker)(th.data)
	for sync.atomic_load(&w.finish) == 0 { _ = c_poll(nil, 0, 1) }
	sync.atomic_store(&w.job.done, 1)
}

@(test)
a_missed_teardown_join_is_recovered_by_the_supervisor :: proc(t: ^testing.T) {
	slot: Trust_Slot
	slot.busy = 1
	slot.job.state = JOB_CLAIMED
	slot.job.sock = -1
	w := Held_Worker{job = &slot.job}
	slot.job.thread = thread.create(held_worker)
	slot.job.thread.data = &w
	thread.start(slot.job.thread)
	ch := Trust_Child{state = .Claimed, fd = -1, cleanup_ok = true}
	testing.expect(t, !trust_teardown(&slot, &ch))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, slot.job_retained, true)
	testing.expect(t, !trust_slot_reap(&slot)) // the worker still runs
	testing.expect_value(t, slot.busy, u32(1))
	sync.atomic_store(&w.finish, 1)
	testing.expect(t, supervise_until_free(&slot, 2000))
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

@(test)
a_child_retained_at_the_deadline_latches_and_is_reaped_later :: proc(t: ^testing.T) {
	fx: Fx
	slot: Trust_Slot
	pid, ok := seam(&fx, -1, -1)
	testing.expect(t, ok)
	slot.busy = 1
	slot.live = pid
	// The exact wait precedes the signal, so an expired deadline always retains.
	testing.expect(t, !slot_drain_live(&slot, 0))
	testing.expect_value(t, slot.retained, pid)
	testing.expect_value(t, slot.live, c.int(0))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect(t, !slot_try_free(&slot))
	testing.expect_value(t, slot.busy, u32(1))
	testing.expect(t, supervise_until_free(&slot, 2000))
	testing.expect(t, gone(pid))
	testing.expect_value(t, slot.retained, c.int(0))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(0))
}

@(test)
a_live_retained_child_keeps_the_slot_until_its_reap :: proc(t: ^testing.T) {
	fx: Fx
	slot: Trust_Slot
	pid, ok := seam(&fx, -1, -1)
	testing.expect(t, ok)
	slot.busy = 1
	slot.retained = pid
	slot.violation = 1
	// The first supervision finds it live, signals it and keeps everything.
	testing.expect(t, !trust_slot_reap(&slot))
	testing.expect_value(t, slot.retained, pid)
	testing.expect_value(t, slot.busy, u32(1))
	testing.expect(t, supervise_until_free(&slot, 2000))
	testing.expect(t, gone(pid))
	testing.expect_value(t, slot.busy, u32(0))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
}

@(test)
a_lost_retained_child_poisons_and_latches :: proc(t: ^testing.T) {
	// PID 1 is not our child, so the exact wait reports ECHILD and sends nothing.
	slot: Trust_Slot
	slot.busy = 1
	slot.retained = 1
	testing.expect(t, !trust_slot_reap(&slot))
	testing.expect_value(t, slot.retained, c.int(0))
	testing.expect_value(t, sync.atomic_load(&slot.poisoned), u32(1))
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, slot.busy, u32(1))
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
		for name in ([?]string{"dual_drain_run", "active_supervise_run", "teardown_miss_run", "echild_run", "retained_pid_reap_run", "retained_pid_lost_run"}) {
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
	slot: Trust_Slot
	fx: Fx
	ctl: Ctl
	h, _ := open_slot(t, &ctl, &slot, &fx)
	testing.expect_value(t, reserve(h, LIM), Reserve_Status.Ok)
	testing.expect_value(t, sync.atomic_load(&fx.launches), 1)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
	release(&h)
	testing.expect(t, supervise_until_free(&slot, 1000))
}
