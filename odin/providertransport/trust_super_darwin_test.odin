#+test
#+build darwin
package providertransport

// Offline tests of the trust supervisor with real forked children and real
// socketpairs, each with its own slot so tests do not share state. A child
// here is a scripted stand in for the evaluator: it never decides trust for
// production and no OS trust store or network is involved. The last test runs
// the real evaluator on a non certificate only, which must be denied.

import "core:c"
import "core:testing"

foreign import tsc "system:c"

@(default_calling_convention = "c")
foreign tsc {
	@(private = "file", link_name = "fork")
	t_fork :: proc() -> c.int ---
	@(private = "file", link_name = "_exit")
	t_exit :: proc(code: c.int) -> ! ---
}

@(private = "file")
Behavior :: enum {
	Trust,
	Deny,
	Stall,      // never reads or answers
	Exit_Stall, // answers, closes the pair, then never exits
	Crash,
	Junk,
	Extra,
	Wrong_Generation,
	Real_Evaluator,
}

@(private = "file")
Fixture :: struct {
	behavior:    Behavior,
	launches:    int,
	fail_launch: bool,
	owned_pid: c.int,
	owned_fd: c.int,
	has_pid, has_fd: bool,
}

@(private = "file")
ID :: Trust_Id{generation = 77, dest = .OpenAi, attempt = 1}

@(private = "file")
read_request :: proc(fd: c.int, buf: []u8) -> int {
	n := 0
	for n < len(buf) {
		r := c_recv(fd, raw_data(buf[n:]), uint(len(buf[n:])), 0)
		if r <= 0 { break }
		n += r
	}
	return n
}

@(private = "file")
send_all :: proc(fd: c.int, data: []u8) {
	sent := 0
	for sent < len(data) {
		r := c_send(fd, raw_data(data[sent:]), uint(len(data[sent:])), 0)
		if r <= 0 { return }
		sent += r
	}
}

@(private = "file")
child_main :: proc(fx: Behavior, fd: c.int) -> c.int {
	if fx == .Stall {
		// Keep the socket unread for the large-send test, but do not let a
		// failed supervisor leave this stand-in running indefinitely.
		_ = c_poll(nil, 0, 30_000)
		return 0
	}
	if fx == .Crash { return 3 }
	if fx == .Real_Evaluator { return trust_child_serve(fd) }
	buf, err := make([]u8, TRUST_REQUEST_MAX + 1)
	if err != nil { return 1 }
	n := read_request(fd, buf)
	certs: [TRUST_MAX_CERTS][]u8
	id, _, ok := trust_request_decode(buf[:n], &certs)
	if !ok { return 1 }
	reply: [TRUST_REPLY_BYTES + 1]u8
	verdict := Trust_Verdict.Trusted
	if fx == .Deny { verdict = .Denied }
	if fx == .Wrong_Generation { id.generation += 1 }
	trust_reply_encode((^[TRUST_REPLY_BYTES]u8)(&reply), id, verdict)
	switch fx {
	case .Junk:
		send_all(fd, reply[:3])
	case .Extra:
		send_all(fd, reply[:])
	case .Exit_Stall:
		send_all(fd, reply[:TRUST_REPLY_BYTES])
		_ = c_close(fd)
		_ = c_poll(nil, 0, 30_000)
	case .Trust, .Deny, .Wrong_Generation, .Stall, .Crash, .Real_Evaluator:
		send_all(fd, reply[:TRUST_REPLY_BYTES])
	}
	return 0
}

@(private = "file")
launch :: proc(ctx: rawptr, child_fd, parent_fd: c.int) -> (c.int, bool) {
	fx := (^Fixture)(ctx)
	fx.launches += 1
	if fx.fail_launch { return 0, false }
	pid := t_fork()
	if pid < 0 { return 0, false }
	if pid == 0 {
		// Keep only the child end, so no descriptor of a concurrent test leaks.
		if parent_fd != child_fd { _ = c_close(parent_fd) }
		for fd in 3 ..< 1024 {
			if c.int(fd) != child_fd && c.int(fd) != parent_fd { _ = c_close(c.int(fd)) }
		}
		t_exit(child_main(fx.behavior, child_fd))
	}
	// The parent owns these independently of the child fields filled by prepare.
	fx.owned_pid, fx.owned_fd = pid, parent_fd
	fx.has_pid, fx.has_fd = true, true
	return pid, true
}

// The launch record is independent of the identities reported by prepare.
@(test)
fixture_handoff_requires_matching_owned_resources :: proc(t: ^testing.T) {
	slot := Trust_Slot{busy = 1}
	fx := Fixture{owned_pid = 42, owned_fd = 7, has_pid = true, has_fd = true}
	ch := Trust_Child{state = .Prepared, pid = 42, fd = 7}
	testing.expect(t, fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	ch.pid = 0
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	ch.pid = 43
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	ch.pid = 42
	ch.fd = 8
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	ch.fd = 0
	fx.owned_fd = 0
	testing.expect(t, fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Failed))
	fx.has_fd = false
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	fx.has_fd = true
	ch.state = .Claimed
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	ch.state = .Prepared
	slot.retained = 42
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	slot.retained = 0
	slot.poisoned = 1
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Ok))
	slot.poisoned = 0
	slot.busy = 0
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, &fx, .Ok))
}

@(private = "file")
fixture_handoff_valid :: proc(slot: ^Trust_Slot, ch: ^Trust_Child, fx: ^Fixture, result: Op) -> bool {
	return result == .Ok && ch.state == .Prepared && fx.has_pid && fx.has_fd &&
		fx.owned_pid > 0 && fx.owned_fd >= 0 && ch.pid == fx.owned_pid && ch.fd == fx.owned_fd &&
		slot.busy == 1 && slot.retained == 0 && slot.poisoned == 0
}

@(private = "file")
Stops :: struct {
	calls:   int,
	at:      int, // first call that stops, zero for never
	stop:    Op,
}

@(private = "file")
probe :: proc(ctx: rawptr) -> Op {
	s := (^Stops)(ctx)
	s.calls += 1
	if s.at > 0 && s.calls >= s.at { return s.stop }
	return .Ok
}

@(private = "file")
Run :: struct {
	slot:    ^Trust_Slot,
	ch:      Trust_Child,
	fx:      Fixture,
	stops:   Stops,
	verdict: Trust_Verdict,
	op:      Op,
	pid:     c.int,
	elapsed: i64,
	primary: bool,
}

// lifetime: each native run uses its own persistent slot; loop cases reuse only a free slot.
@(private = "file")
run_slots: [9]Trust_Slot

@(private = "file")
run :: proc(t: ^testing.T, r: ^Run, certs: [][]u8, window_ms: i64) {
	testing.expect(t, len(certs) > 0)
	if len(certs) == 0 { return }
	req, ok, _ := trust_request_make(ID, certs, context.allocator)
	testing.expect(t, ok && len(req) > 0)
	if !ok || len(req) == 0 { return }
	defer trust_request_free(req, context.allocator)
	trust_child_init(&r.ch)
	prepared := trust_prepare(r.slot, &r.ch, launch, &r.fx)
	valid := prepared == .Ok && r.ch.state == .Prepared && r.ch.pid > 0 && r.ch.fd >= 0 && r.slot.busy == 1 && r.slot.retained == 0 && r.slot.poisoned == 0
	testing.expect(t, valid)
	if !valid {
		if r.ch.pid > 0 && r.slot.busy == 1 && r.slot.poisoned == 0 {
			testing.expect(t, trust_teardown(r.slot, &r.ch))
		}
		return
	}
	r.pid = r.ch.pid
	began := tick_ns()
	stop := Trust_Stop{ctx = &r.stops, probe = probe, end_ns = began + window_ms * MS_TO_NS}
	r.verdict, r.op = trust_exchange(r.slot, &r.ch, ID, req, stop)
	r.elapsed = tick_ns() - began
	primary := fixture_release_complete(r.slot, &r.ch, r.ch.cleanup_ok)
	r.primary = primary
	testing.expect(t, primary)
	if !primary && r.slot.busy == 1 && r.slot.retained == r.pid && r.slot.poisoned == 0 {
		ops := Drain_Ops{probe = native_drain_probe, delay = native_drain_delay}
		recover_retained(r.slot, r.pid, ops)
	}
}

// Every run must leave no descriptor, child or reservation behind.
@(private = "file")
exact_child_is_absent :: proc(wait_result, wait_errno: c.int) -> bool {
	return wait_result == -1 && wait_errno == ECHILD
}

@(test)
diagnostic_wait_requires_echild :: proc(t: ^testing.T) {
	testing.expect(t, exact_child_is_absent(-1, ECHILD))
	testing.expect(t, !exact_child_is_absent(-1, EINTR))
	testing.expect(t, !exact_child_is_absent(0, ECHILD))
}

@(private = "file")
expect_clean :: proc(t: ^testing.T, r: ^Run) {
	testing.expect_value(t, r.ch.fd, c.int(-1))
	testing.expect_value(t, r.ch.pid, c.int(0))
	testing.expect(t, r.ch.cleanup_ok)
	testing.expect(t, r.ch.cleanup_ns <= TRUST_CLEANUP_NS)
	testing.expect_value(t, r.slot.busy, u32(0))
	if r.pid > 0 && r.ch.cleanup_ok && r.slot.busy == 0 && r.slot.poisoned == 0 {
		status: c.int
		result := c_waitpid(r.pid, &status, WNOHANG)
		err := c_errno_loc()^
		testing.expect(t, exact_child_is_absent(result, err))
	}
}

@(private = "file")
small :: proc() -> [][]u8 {
	chain, err := make([][]u8, 2, context.temp_allocator)
	if err != nil { return nil }
	chain[0], err = make([]u8, 40, context.temp_allocator)
	if err != nil { return nil }
	chain[1], err = make([]u8, 60, context.temp_allocator)
	if err != nil { return nil }
	return chain
}

@(test)
matching_reply_and_clean_exit_are_accepted :: proc(t: ^testing.T) {
	r := Run{slot = &run_slots[0], fx = {behavior = .Trust}}
	run(t, &r, small(), 3000)
	testing.expect(t, r.op == .Ok && r.verdict == .Trusted)
	testing.expect_value(t, r.fx.launches, 1)
	expect_clean(t, &r)
}

@(test)
denial_is_a_verdict_not_a_failure :: proc(t: ^testing.T) {
	r := Run{slot = &run_slots[1], fx = {behavior = .Deny}}
	run(t, &r, small(), 3000)
	testing.expect(t, r.op == .Ok && r.verdict == .Denied)
	expect_clean(t, &r)
}

@(test)
stalled_reply_times_out_and_the_child_is_reaped :: proc(t: ^testing.T) {
	r := Run{slot = &run_slots[2], fx = {behavior = .Stall}}
	run(t, &r, small(), 120)
	testing.expect(t, r.op == .Timeout && r.verdict != .Trusted)
	testing.expect(t, r.elapsed >= 100 * MS_TO_NS && r.elapsed < 120 * MS_TO_NS + TRUST_CLEANUP_NS + 300 * MS_TO_NS)
	expect_clean(t, &r)
}

@(test)
stalled_send_of_a_large_chain_times_out :: proc(t: ^testing.T) {
	big, err := make([][]u8, 1, context.temp_allocator)
	testing.expect(t, err == nil)
	if err != nil { return }
	big[0], err = make([]u8, 900_000, context.temp_allocator) // larger than the socket buffers
	testing.expect(t, err == nil)
	if err != nil { return }
	r := Run{slot = &run_slots[3], fx = {behavior = .Stall}}
	run(t, &r, big, 120)
	testing.expect(t, r.op == .Timeout)
	expect_clean(t, &r)
}

@(test)
stalled_exit_after_a_reply_times_out :: proc(t: ^testing.T) {
	r := Run{slot = &run_slots[4], fx = {behavior = .Exit_Stall}}
	run(t, &r, small(), 150)
	testing.expect(t, r.op == .Timeout && r.verdict != .Trusted)
	expect_clean(t, &r)
}

@(test)
each_stop_wins_and_interrupts_the_wait :: proc(t: ^testing.T) {
	for stop in ([?]Op{.Cancelled, .Revoked, .Timeout, .Clock}) {
		r := Run{slot = &run_slots[5], fx = {behavior = .Stall}, stops = {at = 3, stop = stop}}
		run(t, &r, small(), 10_000)
		if !r.primary { break }
		testing.expect_value(t, r.op, stop)
		testing.expect(t, r.verdict != .Trusted)
		testing.expect(t, r.elapsed < 1000 * MS_TO_NS) // nowhere near the window
		expect_clean(t, &r)
		if r.slot.busy != 0 || r.slot.poisoned != 0 { break }
	}
}

@(test)
a_stop_at_the_final_check_denies_a_good_answer :: proc(t: ^testing.T) {
	// Probe calls: the loop probes each pass and once more before success.
	probes := 0
	for at in 1 ..= 500 {
		r := Run{slot = &run_slots[6], fx = {behavior = .Trust}, stops = {at = at, stop = .Revoked}}
		run(t, &r, small(), 3000)
		if !r.primary { break }
		if r.op == .Ok { probes = at; expect_clean(t, &r); break }
		testing.expect(t, r.op == .Revoked && r.verdict != .Trusted)
		expect_clean(t, &r)
		if r.slot.busy != 0 || r.slot.poisoned != 0 { break }
	}
	testing.expect(t, probes > 1) // late stops are the ones that let it through
}

@(test)
bad_replies_and_crashes_fail_closed :: proc(t: ^testing.T) {
	for b in ([?]Behavior{.Junk, .Extra, .Wrong_Generation, .Crash}) {
		r := Run{slot = &run_slots[7], fx = {behavior = b}}
		run(t, &r, small(), 3000)
		if !r.primary { break }
		testing.expectf(t, r.op == .Failed && r.verdict != .Trusted, "behavior %v op %v", b, r.op)
		expect_clean(t, &r)
		if r.slot.busy != 0 || r.slot.poisoned != 0 { break }
	}
}

@(test)
real_evaluator_denies_a_non_certificate :: proc(t: ^testing.T) {
	r := Run{slot = &run_slots[8], fx = {behavior = .Real_Evaluator}}
	run(t, &r, small(), 5000)
	testing.expect(t, r.op == .Ok && r.verdict == .Denied)
	expect_clean(t, &r)
}

// lifetime: retained children keep this owner if a teardown misses its bound.
@(private = "file")
saturation_slot: Trust_Slot

// The primary result is latched before recovery can change the slot.
@(private = "file")
fixture_release_complete :: proc(slot: ^Trust_Slot, ch: ^Trust_Child, teardown_ok: bool) -> bool {
	return teardown_ok && ch.cleanup_ok && ch.cleanup_ns <= TRUST_CLEANUP_NS &&
		ch.state == .Done && ch.pid == 0 && ch.fd == -1 &&
		slot.busy == 0 && slot.retained == 0 && slot.poisoned == 0
}

@(test)
fixture_release_requires_every_ownership_invariant :: proc(t: ^testing.T) {
	slot: Trust_Slot
	ch := Trust_Child{state = .Done, fd = -1, cleanup_ok = true}
	testing.expect(t, fixture_release_complete(&slot, &ch, true))
	slot.busy = 1
	testing.expect(t, !fixture_release_complete(&slot, &ch, true))
	slot.busy = 0
	slot.retained = 42
	testing.expect(t, !fixture_release_complete(&slot, &ch, true))
	slot.retained = 0
	slot.poisoned = 1
	testing.expect(t, !fixture_release_complete(&slot, &ch, true))
	slot.poisoned = 0
	ch.cleanup_ns = TRUST_CLEANUP_NS + 1
	testing.expect(t, !fixture_release_complete(&slot, &ch, true))
	ch.cleanup_ns = 0
	testing.expect(t, !fixture_release_complete(&slot, &ch, false))
}

@(private = "file")
finish_explicit_teardown :: proc(t: ^testing.T, slot: ^Trust_Slot, ch: ^Trust_Child) -> bool {
	pid := ch.pid
	teardown_ok := trust_teardown(slot, ch)
	primary := fixture_release_complete(slot, ch, teardown_ok)
	testing.expect(t, primary)
	if !primary && pid > 0 && slot.busy == 1 && slot.retained == pid && slot.poisoned == 0 {
		ops := Drain_Ops{probe = native_drain_probe, delay = native_drain_delay}
		recover_retained(slot, pid, ops)
	}
	return primary
}

@(test)
slot_saturates_without_queueing_and_is_reusable :: proc(t: ^testing.T) {
	slot := &saturation_slot
	fx := Fixture{behavior = .Stall}
	a, b: Trust_Child
	trust_child_init(&a)
	trust_child_init(&b)
	first := trust_prepare(slot, &a, launch, &fx)
	testing.expect_value(t, first, Op.Ok)
	if first != .Ok { return }
	attempts := 0
	second := trust_prepare(slot, &b, refuse_launch, &attempts)
	testing.expect(t, second == .Failed && attempts == 0 && fx.launches == 1 && b.fd == -1)
	if !finish_explicit_teardown(t, slot, &a) { return }
	// Repeated close must not release a later owner's reservation.
	again := trust_prepare(slot, &b, launch, &fx)
	testing.expect_value(t, again, Op.Ok)
	if again != .Ok { return }
	testing.expect(t, trust_teardown(slot, &a))
	testing.expect_value(t, slot.busy, u32(1))
	if !finish_explicit_teardown(t, slot, &b) { return }
	testing.expect(t, trust_teardown(slot, &b))
	testing.expect_value(t, slot.busy, u32(0))
}

@(test)
launch_failure_and_missing_launcher_release_everything :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx := Fixture{fail_launch = true}
	ch: Trust_Child
	trust_child_init(&ch)
	testing.expect_value(t, trust_prepare(&slot, &ch, launch, &fx), Op.Failed)
	testing.expect_value(t, fx.launches, 1)
	testing.expect(t, ch.state == .Empty && ch.fd == -1 && slot.busy == 0)
	testing.expect_value(t, trust_prepare(&slot, &ch, nil, nil), Op.Failed)
	testing.expect_value(t, slot.busy, u32(0))
}

// lifetime: this owner survives a missed expiry teardown.
@(private = "file")
expiry_slot: Trust_Slot

// lifetime: this record survives a rejected handoff that cannot safely drain.
@(private = "file")
expiry_fixture: Fixture

@(test)
expired_reservation_is_refused_and_reaped :: proc(t: ^testing.T) {
	certs := small()
	testing.expect(t, len(certs) > 0)
	if len(certs) == 0 { return }
	req, made, _ := trust_request_make(ID, certs, context.allocator)
	testing.expect(t, made && len(req) > 0)
	if !made || len(req) == 0 { return }
	defer trust_request_free(req, context.allocator)
	slot := &expiry_slot
	fx := &expiry_fixture
	// Do not overwrite an acquisition retained by a previous failed setup.
	if fx.has_pid || fx.has_fd { testing.expect(t, false); return }
	fx.behavior = .Trust
	ch: Trust_Child
	trust_child_init(&ch)
	prepared := trust_prepare(slot, &ch, launch, fx)
	valid := fixture_handoff_valid(slot, &ch, fx, prepared)
	testing.expect(t, valid)
	if !valid {
		if fx.has_fd {
			fd := fx.owned_fd
			fx.has_fd = false
			testing.expect(t, c_close(fd) == 0)
		}
		if fx.has_pid && fx.owned_pid > 0 && slot.busy == 1 && slot.retained == 0 && slot.poisoned == 0 {
			pid := fx.owned_pid
			fx.has_pid = false
			cleanup := Trust_Child{state = .Prepared, pid = pid, fd = -1}
			_ = finish_explicit_teardown(t, slot, &cleanup)
		}
		return
	}
	fx.has_pid, fx.has_fd = false, false // transfer to ch once
	pid := ch.pid
	ch.prepared_ns -= TRUST_PREPARED_TTL_NS + 1
	s: Stops
	_, op := trust_exchange(slot, &ch, ID, req, {ctx = &s, probe = probe, end_ns = tick_ns() + 3 * SECOND_NS})
	testing.expect_value(t, op, Op.Failed)
	testing.expect_value(t, s.calls, 0) // no effect happened
	primary := fixture_release_complete(slot, &ch, ch.cleanup_ok)
	testing.expect(t, primary)
	if !primary && slot.busy == 1 && slot.retained == pid && slot.poisoned == 0 {
		ops := Drain_Ops{probe = native_drain_probe, delay = native_drain_delay}
		recover_retained(slot, pid, ops)
	}
	testing.expect_value(t, slot.busy, u32(0))
	if ch.cleanup_ok && slot.busy == 0 && slot.poisoned == 0 {
		status: c.int
		result := c_waitpid(pid, &status, WNOHANG)
		err := c_errno_loc()^
		testing.expect(t, exact_child_is_absent(result, err))
	}
}

// Move only an actually prepared child into the retained slot. The caller
// retains ownership of the channel and closes it after supervision.
@(private = "file")
retain_prepared_fixture :: proc(slot: ^Trust_Slot, ch: ^Trust_Child) -> bool {
	if ch.state != .Prepared || ch.pid <= 0 || ch.fd < 0 || slot.retained != 0 || slot.busy != 1 || slot.poisoned != 0 { return false }
	slot.retained = ch.pid
	ch.pid = 0
	return true
}

@(test)
fixture_rejects_invalid_child_ownership :: proc(t: ^testing.T) {
	slot := Trust_Slot{busy = 1}
	ch: Trust_Child
	trust_child_init(&ch)
	testing.expect(t, !retain_prepared_fixture(&slot, &ch))
	ch.state = .Prepared
	ch.fd = 0 // a valid descriptor number must not make a zero PID valid
	testing.expect(t, !retain_prepared_fixture(&slot, &ch))
	testing.expect(t, slot.retained == 0 && ch.pid == 0 && ch.fd == 0)
}

// lifetime: this slot persists even if every bounded drain attempt misses.
@(private = "file")
retained_fixture_slot: Trust_Slot

@(private = "file")
Drain_Ops :: struct {
	ctx: rawptr,
	probe: proc(ctx: rawptr, slot: ^Trust_Slot) -> bool,
	delay: proc(ctx: rawptr),
}

@(private = "file")
native_drain_probe :: proc(ctx: rawptr, slot: ^Trust_Slot) -> bool {
	return trust_slot_reap(slot)
}

@(private = "file")
native_drain_delay :: proc(ctx: rawptr) { _ = c_poll(nil, 0, 5) }

// Never probe an identity that has been replaced, released, or poisoned.
@(private = "file")
drain_pass :: proc(slot: ^Trust_Slot, pid: c.int, count: int, ops: Drain_Ops) -> bool {
	for _ in 0 ..< count {
		if slot.busy != 1 || slot.retained != pid || pid <= 0 || slot.poisoned != 0 { return false }
		if ops.probe(ops.ctx, slot) {
			return slot.busy == 0 && slot.retained == 0 && slot.poisoned == 0
		}
		if slot.busy != 1 || slot.retained != pid || slot.poisoned != 0 { return false }
		ops.delay(ops.ctx)
	}
	return false
}

// Recovery never changes the caller's already recorded primary result.
@(private = "file")
recover_retained :: proc(slot: ^Trust_Slot, pid: c.int, ops: Drain_Ops) {
	if !drain_pass(slot, pid, 200, ops) { _ = drain_pass(slot, pid, 200, ops) }
}

@(private = "file")
Drain_Record :: struct { calls, delays, reap_at, poison_at, limit: int, bad: bool, pid: c.int, false_reap, leave_busy: bool }

@(private = "file")
record_drain :: proc(ctx: rawptr, slot: ^Trust_Slot) -> bool {
	r := (^Drain_Record)(ctx)
	r.calls += 1
	if r.calls > r.limit || slot.retained != r.pid {
		r.bad = true
		slot.retained = 0
		slot.busy = 1
		slot.poisoned = 1
		slot.violation = 1
		return false
	}
	if r.calls == r.poison_at { slot.retained = 0; slot.poisoned = 1; slot.violation = 1; return false }
	if r.calls == r.reap_at {
		slot.retained = 0
		if !r.leave_busy { slot.busy = 0 }
		return !r.false_reap
	}
	return false
}

@(private = "file")
record_delay :: proc(ctx: rawptr) { (^Drain_Record)(ctx).delays += 1 }

@(test)
recorded_drain_overrun_is_terminal :: proc(t: ^testing.T) {
	slot := Trust_Slot{busy = 1, retained = 42}
	r := Drain_Record{limit = 1, pid = 42}
	// lifetime: this test owns r throughout both recorded calls.
	ops := Drain_Ops{ctx = &r, probe = record_drain, delay = record_delay}
	testing.expect(t, !drain_pass(&slot, 42, 2, ops))
	testing.expect(t, r.bad && r.calls == 2 && slot.busy == 1 && slot.retained == 0 && slot.poisoned == 1 && slot.violation == 1)
	recover_retained(&slot, 42, ops)
	testing.expect_value(t, r.calls, 2)
}

@(test)
retained_drain_requires_successful_probe_and_release :: proc(t: ^testing.T) {
	for row in ([?]struct { false_reap, leave_busy, want: bool }{
		{false, false, true}, {true, false, false}, {false, true, false},
	}) {
		slot := Trust_Slot{busy = 1, retained = 42}
		r := Drain_Record{reap_at = 200, limit = 200, pid = 42, false_reap = row.false_reap, leave_busy = row.leave_busy}
		// lifetime: r belongs to this test throughout the recorded drain.
		ops := Drain_Ops{ctx = &r, probe = record_drain, delay = record_delay}
		result := drain_pass(&slot, 42, 200, ops)
		testing.expect(t, result == row.want && r.calls == 200 && r.delays == 199 && !r.bad)
	}
}

@(test)
retained_drain_is_bounded_and_preserves_identity :: proc(t: ^testing.T) {
	for reap_at in ([?]int{202, 402, 0}) {
		slot := Trust_Slot{busy = 1, retained = 42}
		r := Drain_Record{reap_at = reap_at, limit = 601, pid = 42}
		// lifetime: the test owns r for all calls through ops.
		ops := Drain_Ops{ctx = &r, probe = record_drain, delay = record_delay}
		primary := drain_pass(&slot, 42, 201, ops)
		testing.expect(t, !primary && r.calls == 201 && slot.retained == 42)
		recover_retained(&slot, 42, ops)
		testing.expect(t, !r.bad)
		if reap_at == 0 {
			testing.expect(t, r.calls == 601 && slot.busy == 1 && slot.retained == 42)
		} else {
			testing.expect(t, r.calls == reap_at && slot.busy == 0 && slot.retained == 0)
		}
	}
	slot := Trust_Slot{busy = 1, retained = 42}
	r := Drain_Record{poison_at = 2, limit = 2, pid = 42}
	// lifetime: the test owns r until the injected operations finish.
	ops := Drain_Ops{ctx = &r, probe = record_drain, delay = record_delay}
	testing.expect(t, !drain_pass(&slot, 42, 200, ops))
	recover_retained(&slot, 42, ops)
	testing.expect(t, r.calls == 2 && !r.bad && slot.poisoned == 1 && slot.violation == 1 && slot.retained == 0 && slot.busy == 1)

	lost_slot := Trust_Slot{busy = 1, retained = 42}
	lost := Drain_Record{poison_at = 202, limit = 202, pid = 42}
	// lifetime: lost is owned by this test for the entire recovery sequence.
	lost_ops := Drain_Ops{ctx = &lost, probe = record_drain, delay = record_delay}
	testing.expect(t, !drain_pass(&lost_slot, 42, 201, lost_ops))
	recover_retained(&lost_slot, 42, lost_ops)
	testing.expect(t, lost.calls == 202 && !lost.bad && lost_slot.busy == 1 && lost_slot.retained == 0 && lost_slot.poisoned == 1 && lost_slot.violation == 1)
}

@(private = "file")
refuse_launch :: proc(ctx: rawptr, child_fd, parent_fd: c.int) -> (c.int, bool) {
	(^int)(ctx)^ += 1
	return 0, false
}

@(test)
unreaped_child_keeps_its_slot_until_reaped :: proc(t: ^testing.T) {
	// lifetime: retained_fixture_slot remains valid after this test returns.
	slot := &retained_fixture_slot
	fx := Fixture{behavior = .Stall}
	ch: Trust_Child
	trust_child_init(&ch)
	prepared := trust_prepare(slot, &ch, launch, &fx)
	testing.expect_value(t, prepared, Op.Ok)
	if prepared != .Ok { return }
	if !retain_prepared_fixture(slot, &ch) {
		testing.expect(t, false)
		if ch.pid > 0 { testing.expect(t, trust_teardown(slot, &ch)) }
		return
	}
	pid := slot.retained
	first_reaped := trust_slot_reap(slot)
	retained := !first_reaped && slot.retained == pid && slot.busy == 1 && slot.poisoned == 0
	testing.expect(t, retained)
	if retained {
		other: Trust_Child
		trust_child_init(&other)
		attempts := 0
		second := trust_prepare(slot, &other, refuse_launch, &attempts)
		testing.expect(t, second == .Failed && attempts == 0 && fx.launches == 1)
		testing.expect(t, other.pid == 0 && other.fd == -1 && slot.retained == pid && slot.busy == 1)
	}
	fd := ch.fd
	ch.fd = -1
	closed := c_close(fd) == 0
	testing.expect(t, closed)
	ops := Drain_Ops{probe = native_drain_probe, delay = native_drain_delay}
	if retained {
		primary := drain_pass(slot, pid, 200, ops)
		testing.expect(t, primary)
		if !primary {
			recover_retained(slot, pid, ops)
		}
	}
}
