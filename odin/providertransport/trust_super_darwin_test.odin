#+test
#+build darwin
package providertransport

// Offline tests of the trust supervisor with real forked children and real
// socketpairs, each with its own slot so tests do not share state. A child
// here is a scripted stand in for the evaluator: it never decides trust for
// production and no OS trust store or network is involved. The last test runs
// the real evaluator on a non certificate only, which must be denied.

import "core:c"
import "core:sync"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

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
	Stall,      // never reads or answers, exits after one finite 30 s poll
	Exit_Stall, // answers, closes the pair, stays for one finite 30 s poll, far past every window
	Crash,
	Junk,
	Extra,
	Wrong_Generation,
	Wrong_Operation,
	Real_Evaluator,
}

@(private = "file")
Fixture :: struct {
	behavior:    Behavior,
	launches:    int,
	fail_launch: bool,
	acquired:    Acquisition, // reset for every attempt, empty once transferred
}

// What a launch really acquired, recorded apart from what prepare reports.
@(private = "file")
Acquisition :: struct {
	pid, fd:         c.int,
	has_pid, has_fd: bool, // fd zero is a valid descriptor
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
	if fx == .Wrong_Operation {
		id.dest = .OpenRouter_Extractions if id.dest == .OpenRouter_Decisions else .OpenRouter_Decisions
	}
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
	case .Trust, .Deny, .Wrong_Generation, .Wrong_Operation, .Stall, .Crash, .Real_Evaluator:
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
	fx.acquired = {pid = pid, fd = parent_fd, has_pid = true, has_fd = true}
	return pid, true
}

// The launch record is independent of the identities reported by prepare.
@(test)
fixture_handoff_requires_matching_owned_resources :: proc(t: ^testing.T) {
	slot := Trust_Slot{busy = 1}
	got := Acquisition{pid = 42, fd = 7, has_pid = true, has_fd = true}
	ch := Trust_Child{state = .Prepared, pid = 42, fd = 7}
	testing.expect(t, fixture_handoff_valid(&slot, &ch, got, .Ok))
	ch.pid = 0
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Ok))
	ch.pid = 43
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Ok))
	ch.pid = 42
	ch.fd = 8
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Ok))
	ch.fd = 0
	got.fd = 0
	testing.expect(t, fixture_handoff_valid(&slot, &ch, got, .Ok))
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Failed))
	got.has_fd = false
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Ok))
	got.has_fd = true
	ch.state = .Claimed
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Ok))
	ch.state = .Prepared
	slot.retained = 42
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Ok))
	slot.retained = 0
	sync.atomic_store(&slot.poisoned, 1)
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Ok))
	sync.atomic_store(&slot.poisoned, 0)
	sync.atomic_store(&slot.busy, 0)
	testing.expect(t, !fixture_handoff_valid(&slot, &ch, got, .Ok))
}

@(private = "file")
fixture_handoff_valid :: proc(slot: ^Trust_Slot, ch: ^Trust_Child, got: Acquisition, result: Op) -> bool {
	return result == .Ok && ch.state == .Prepared && got.has_pid && got.has_fd &&
		got.pid > 0 && got.fd >= 0 && ch.pid == got.pid && ch.fd == got.fd &&
		sync.atomic_load(&slot.busy) == 1 && slot.retained == 0 && sync.atomic_load(&slot.poisoned) == 0
}

// The operations every scenario runs through, native here and recorded below.
@(private = "file")
Harness :: struct {
	ctx:      rawptr,
	prepare:  proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child, fx: ^Fixture) -> Op,
	exchange: proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child, req: []u8, stop: Trust_Stop) -> (Trust_Verdict, Op),
	teardown: proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child) -> bool,
	close:    proc(ctx: rawptr, fd: c.int) -> bool,
	drain:    Drain_Ops,
}

@(private = "file")
native_prepare :: proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child, fx: ^Fixture) -> Op {
	return trust_prepare(slot, ch, launch, fx)
}

@(private = "file")
native_exchange :: proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child, req: []u8, stop: Trust_Stop) -> (Trust_Verdict, Op) {
	return trust_exchange(slot, ch, ID, req, stop)
}

@(private = "file")
native_teardown :: proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child) -> bool {
	return trust_teardown(slot, ch)
}

@(private = "file")
native_close_fd :: proc(ctx: rawptr, fd: c.int) -> bool {
	return c_close(fd) == 0
}

@(private = "file")
native_harness :: proc() -> Harness {
	return {
		prepare = native_prepare, exchange = native_exchange, teardown = native_teardown,
		close = native_close_fd, drain = {probe = native_drain_probe, delay = native_drain_delay},
	}
}

// The slot under test and the one that supervises a child the first cannot.
@(private = "file")
Owner_Slots :: struct {
	slot:  Trust_Slot,
	spare: Trust_Slot,
}

@(private = "file")
Scenario :: struct {
	ops:    Harness,
	owners: ^Owner_Slots,
}

// Releases what a refused handoff really acquired: the acquired descriptor is
// closed once and the acquired PID is drained even when the close fails. The
// reported identities are never used. Another owner and a poisoned slot are
// left as they are, so the child then moves to the spare slot. What neither
// slot can take stays in the record.
//
// prior names what the current holder of the slot owns, for a contender that
// was not refused. The slot and the holder's child and descriptor are then not
// the contender's: only its own distinct resources are released, and its child
// goes to the spare slot. A busy slot alone never says whose reservation it is.
@(private = "file")
fixture_rollback :: proc(sc: Scenario, fx: ^Fixture, result: Op, prior: Maybe(Acquisition) = nil) {
	got := &fx.acquired
	holder, contended := prior.?
	// A successful prepare reserved the slot, unless another owner holds it.
	if !got.has_pid && !got.has_fd && (contended || result != .Ok) { return }
	if got.has_fd {
		got.has_fd = false
		if !contended || got.fd != holder.fd {
			_ = sc.ops.close(sc.ops.ctx, got.fd) // never retried, the number may be reused
		}
	}
	pid := got.pid if got.has_pid && got.pid > 0 else 0
	slot := &sc.owners.slot
	if !contended && sync.atomic_load(&slot.busy) == 1 && slot.retained == 0 && sync.atomic_load(&slot.poisoned) == 0 {
		got.has_pid = false
		cleanup := Trust_Child{state = .Prepared, pid = pid, fd = -1, cleanup_ok = true}
		if !sc.ops.teardown(sc.ops.ctx, slot, &cleanup) && pid > 0 { recover_retained(slot, pid, sc.ops.drain) }
		return
	}
	if pid == 0 || (contended && pid == holder.pid) { got.has_pid = false; return }
	if slot.retained == pid { // already supervised there, never twice
		got.has_pid = false
		if !contended { recover_retained(slot, pid, sc.ops.drain) }
		return
	}
	spare := &sc.owners.spare
	if sync.atomic_load(&spare.busy) != 0 || spare.retained != 0 || sync.atomic_load(&spare.poisoned) != 0 { return }
	got.has_pid = false
	sync.atomic_store(&spare.busy, 1)
	spare.retained = pid
	sync.atomic_store(&spare.violation, 1)
	recover_retained(spare, pid, sc.ops.drain)
}

// The one checked handoff. On true the child in ch is the acquired one and the
// record is empty. On false nothing is left to the caller.
@(private = "file")
fixture_acquire :: proc(sc: Scenario, ch: ^Trust_Child, fx: ^Fixture) -> bool {
	// An earlier acquisition that nothing could supervise is never overwritten.
	if fx.acquired.has_pid || fx.acquired.has_fd { return false }
	fx.acquired = {}
	trust_child_init(ch)
	result := sc.ops.prepare(sc.ops.ctx, &sc.owners.slot, ch, fx)
	if fixture_handoff_valid(&sc.owners.slot, ch, fx.acquired, result) {
		fx.acquired = {} // transferred to ch once
		return true
	}
	fixture_rollback(sc, fx, result)
	trust_child_init(ch) // the report owns nothing
	return false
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
	owners:   ^Owner_Slots,
	ch:       Trust_Child,
	fx:       Fixture,
	stops:    Stops,
	verdict:  Trust_Verdict,
	op:       Op,
	pid:      c.int,
	elapsed:  i64,
	accepted: bool,
	primary:  bool,
}

// lifetime: each native run uses its own persistent slots; loop cases reuse only free ones.
@(private = "file")
run_owners: [9]Owner_Slots

@(private = "file")
run_scenario :: proc(sc: Scenario, r: ^Run, req: []u8, window_ms: i64) {
	r.accepted = fixture_acquire(sc, &r.ch, &r.fx)
	if !r.accepted { return }
	slot := &sc.owners.slot
	r.pid = r.ch.pid
	began := tick_ns()
	stop := Trust_Stop{ctx = &r.stops, probe = probe, end_ns = began + window_ms * MS_TO_NS}
	r.verdict, r.op = sc.ops.exchange(sc.ops.ctx, slot, &r.ch, req, stop)
	r.elapsed = tick_ns() - began
	r.primary = fixture_release_complete(slot, &r.ch, r.ch.cleanup_ok)
	if !r.primary && sync.atomic_load(&slot.busy) == 1 && slot.retained == r.pid && sync.atomic_load(&slot.poisoned) == 0 {
		recover_retained(slot, r.pid, sc.ops.drain)
	}
}

@(private = "file")
run :: proc(t: ^testing.T, r: ^Run, certs: [][]u8, window_ms: i64) {
	testing.expect(t, len(certs) > 0)
	if len(certs) == 0 { return }
	req, ok, _ := trust_request_make(ID, certs, context.allocator)
	testing.expect(t, ok && len(req) > 0)
	if !ok || len(req) == 0 { return }
	defer trust_request_free(req, context.allocator)
	run_scenario({ops = native_harness(), owners = r.owners}, r, req, window_ms)
	testing.expect(t, r.accepted)
	testing.expect(t, r.primary)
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
	testing.expect_value(t, sync.atomic_load(&r.owners.slot.busy), u32(0))
	if r.pid > 0 && r.ch.cleanup_ok && sync.atomic_load(&r.owners.slot.busy) == 0 && sync.atomic_load(&r.owners.slot.poisoned) == 0 {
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
	r := Run{owners = &run_owners[0], fx = {behavior = .Trust}}
	run(t, &r, small(), 3000)
	testing.expect(t, r.op == .Ok && r.verdict == .Trusted)
	testing.expect_value(t, r.fx.launches, 1)
	expect_clean(t, &r)
}

@(test)
denial_is_a_verdict_not_a_failure :: proc(t: ^testing.T) {
	r := Run{owners = &run_owners[1], fx = {behavior = .Deny}}
	run(t, &r, small(), 3000)
	testing.expect(t, r.op == .Ok && r.verdict == .Denied)
	expect_clean(t, &r)
}

@(test)
stalled_reply_times_out_and_the_child_is_reaped :: proc(t: ^testing.T) {
	r := Run{owners = &run_owners[2], fx = {behavior = .Stall}}
	run(t, &r, small(), 120)
	testing.expect(t, r.op == .Timeout && r.verdict != .Trusted)
	testing.expect(t, r.elapsed >= 100 * MS_TO_NS && r.elapsed < 120 * MS_TO_NS + TRUST_CLEANUP_NS + 300 * MS_TO_NS)
	expect_clean(t, &r)
}

@(private = "file")
delay_finished_cleanup :: proc(s: ^Trust_Slot, point: Launch_Probe) {
	if point == .Owner_Finish { wait_past_cleanup(s) }
}

@(private = "file")
delay_owned_pid :: proc(s: ^Trust_Slot, point: Launch_Probe) {
	if point == .Teardown_Drain { wait_past_cleanup(s) }
}

@(test)
cleanup_deadline_includes_the_last_nanosecond :: proc(t: ^testing.T) {
	d := TRUST_CLEANUP_NS
	testing.expect(t, cleanup_in_time(d - 1, d))
	testing.expect(t, cleanup_in_time(d, d))
	testing.expect(t, !cleanup_in_time(d + 1, d))
}

@(private = "file")
expect_late_cleanup :: proc(t: ^testing.T, slot: ^Trust_Slot, ch: ^Trust_Child, fd: c.int) {
	testing.expect(t, !ch.cleanup_ok)
	testing.expect_value(t, ch.state, Child_State.Done)
	testing.expect_value(t, ch.fd, c.int(-1))
	testing.expect_value(t, ch.pid, c.int(0))
	testing.expect(t, ch.cleanup_ns > TRUST_CLEANUP_NS)
	testing.expect_value(t, slot.timing.return_ns - slot.timing.detect_ns, ch.cleanup_ns)
	testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	testing.expect_value(t, c_fcntl(fd, F_GETFD, 0), c.int(-1))

	// Reuse the descriptor number and verify that repeat teardown cannot close it.
	next := c_fcntl(0, F_DUPFD_CLOEXEC, fd)
	if !testing.expect(t, next >= 0) { return }
	defer _ = c_close(next)
	testing.expect_value(t, next, fd)
	testing.expect(t, !trust_teardown(slot, ch))
	testing.expect(t, c_fcntl(next, F_GETFD, 0) >= 0)
}

@(test)
a_stalled_reply_keeps_its_timeout_when_final_cleanup_is_late :: proc(t: ^testing.T) {
	@(static) slot: Trust_Slot
	defer dispose_slot(t, &slot)
	fx := Fixture{behavior = .Stall}
	ch: Trust_Child
	trust_child_init(&ch)
	slot.probe = delay_finished_cleanup
	if !testing.expect_value(t, trust_prepare(&slot, &ch, launch, &fx), Op.Ok) { return }
	defer trust_teardown(&slot, &ch)
	pid, fd := ch.pid, ch.fd
	req, made, _ := trust_request_make(ID, small(), context.allocator)
	if !testing.expect(t, made) { return }
	defer trust_request_free(req, context.allocator)
	stops: Stops
	verdict, op := trust_exchange(&slot, &ch, ID, req, {ctx = &stops, probe = probe, end_ns = tick_ns() + 120 * MS_TO_NS})
	testing.expect(t, op == .Timeout && verdict != .Trusted)
	expect_late_cleanup(t, &slot, &ch, fd)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	expect_disposal_counts(t, &slot, 1, 0)
	testing.expect(t, gone(&slot, pid))
}

@(test)
acceptance_requires_on_time_cleanup_and_preserves_the_exchange_stop :: proc(t: ^testing.T) {
	@(static) slots: [3]Trust_Slot
	for i in 0 ..< len(slots) { acceptance_cleanup_case(t, &slots[i], i) }
}

@(test)
typed_trust_exchange_requires_the_exact_operation :: proc(t: ^testing.T) {
	Case :: struct {
		dest:     Destination,
		behavior: Behavior,
	}
	cases := [?]Case{
		{.OpenRouter_Decisions, .Trust},
		{.OpenRouter_Extractions, .Trust},
		{.TypeSafe_SystemOne, .Trust},
		{.OpenRouter_Decisions, .Wrong_Operation},
		{.OpenRouter_Extractions, .Wrong_Operation},
		{.TypeSafe_SystemOne, .Wrong_Generation},
	}
	@(static) slots: [len(cases)]Trust_Slot
	no_stop :: proc(_: rawptr) -> bool { return false }
	now :: proc(_: rawptr) -> i64 { return 0 }
	for tc, i in cases {
		slot := &slots[i]
		defer dispose_slot(t, slot)
		fx := Fixture{behavior = tc.behavior}
		h, opened := open(tc.dest, "", Control{cancelled = no_stop, revoked = no_stop, now_ms = now, end_ms = 10_000})
		if !testing.expect_value(t, opened, Open_Status.Ok) { return }
		defer release(&h)
		st := state_of(rawptr(h))
		st.native.slot = slot
		st.native.launch = launch
		// lifetime: fx lives through the reserved launch and its teardown.
		st.native.launch_ctx = &fx
		limits := http.Limits{connect = 3 * time.Second, request = 3 * time.Second, idle = 3 * time.Second}
		if !testing.expect_value(t, reserve(h, limits), Reserve_Status.Ok) { return }
		der := [1]u8{0x30} // the scripted child checks the frame, not the certificate
		verdict, status := native_acceptance_exchange(st, der[:])
		testing.expect_value(t, verdict, Trust_Verdict.Trusted if tc.behavior == .Trust else .Failed)
		testing.expect_value(t, status, Reserve_Status.Ok if tc.behavior == .Trust else .Launch_Failed)
		testing.expect_value(t, fx.launches, 1)
		testing.expect(t, st.native.trust.cleanup_ok)
		expect_disposal_counts(t, slot, 1, 1)
		testing.expect(t, gone(slot, fx.acquired.pid))
	}
}

@(private = "file")
acceptance_cleanup_case :: proc(t: ^testing.T, slot: ^Trust_Slot, i: int) {
	defer dispose_slot(t, slot)
	no_stop :: proc(_: rawptr) -> bool { return false }
	now :: proc(_: rawptr) -> i64 { return 0 }
	h, opened := open(.OpenAi, "", Control{cancelled = no_stop, revoked = no_stop, now_ms = now, end_ms = 120_000})
	if !testing.expect_value(t, opened, Open_Status.Ok) { return }
	defer release(&h)
	fx := Fixture{behavior = .Stall if i == 2 else .Trust}
	st := state_of(rawptr(h))
	st.native.slot = slot
	st.native.launch = launch
	st.native.launch_ctx = &fx
	defer trust_teardown(slot, &st.native.trust)
	if i == 1 { slot.probe = delay_finished_cleanup }
	if i == 2 { slot.probe = delay_owned_pid }
	limits := http.Limits{connect = 2 * time.Second, request = 2 * time.Second, idle = 2 * time.Second}
	if !testing.expect_value(t, reserve_guarded(h, limits), Reserve_Status.Ok) { return }
	pid, fd := fx.acquired.pid, fx.acquired.fd
	if i == 2 { st.phase_end = min(st.phase_end, tick_ns() + 120 * MS_TO_NS) }
	verdict, status := native_acceptance_exchange(st, small()[0])
	switch i {
	case 0:
		testing.expect_value(t, verdict, Trust_Verdict.Trusted)
		testing.expect_value(t, status, Reserve_Status.Ok)
		testing.expect(t, st.native.trust.cleanup_ok && !st.facts.cleanup_failed)
	case 1, 2:
		testing.expect_value(t, verdict, Trust_Verdict.Failed)
		testing.expect_value(t, status, Reserve_Status.Timeout if i == 2 else .Launch_Failed)
		testing.expect(t, st.facts.cleanup_failed)
		expect_late_cleanup(t, slot, &st.native.trust, fd)
	case:
		testing.expect(t, false, "missing acceptance case")
	}
	if i == 2 {
		sync.mutex_lock(&slot.mu)
		retained, job_retained := slot.retained, slot.job_retained
		sync.mutex_unlock(&slot.mu)
		testing.expect_value(t, retained, pid)
		testing.expect(t, job_retained)
		testing.expect_value(t, sync.atomic_load(&slot.busy), u32(1))
		expect_disposal_counts(t, slot, 0, 0)
		if !expect_disposed(t, slot, 2000) { return }
		testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1))
	}
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	expect_disposal_counts(t, slot, 1, 1)
	testing.expect(t, gone(slot, pid))
}

@(test)
stalled_send_of_a_large_chain_times_out :: proc(t: ^testing.T) {
	big, err := make([][]u8, 1, context.temp_allocator)
	testing.expect(t, err == nil)
	if err != nil { return }
	big[0], err = make([]u8, 900_000, context.temp_allocator) // larger than the socket buffers
	testing.expect(t, err == nil)
	if err != nil { return }
	r := Run{owners = &run_owners[3], fx = {behavior = .Stall}}
	run(t, &r, big, 120)
	testing.expect(t, r.op == .Timeout)
	expect_clean(t, &r)
}

@(test)
stalled_exit_after_a_reply_times_out :: proc(t: ^testing.T) {
	r := Run{owners = &run_owners[4], fx = {behavior = .Exit_Stall}}
	run(t, &r, small(), 150)
	testing.expect(t, r.op == .Timeout && r.verdict != .Trusted)
	expect_clean(t, &r)
}

@(test)
each_stop_wins_and_interrupts_the_wait :: proc(t: ^testing.T) {
	for stop in ([?]Op{.Cancelled, .Revoked, .Timeout, .Clock}) {
		r := Run{owners = &run_owners[5], fx = {behavior = .Stall}, stops = {at = 3, stop = stop}}
		run(t, &r, small(), 10_000)
		if !r.primary { break }
		testing.expect_value(t, r.op, stop)
		testing.expect(t, r.verdict != .Trusted)
		testing.expect(t, r.elapsed < 1000 * MS_TO_NS) // nowhere near the window
		expect_clean(t, &r)
		if sync.atomic_load(&r.owners.slot.busy) != 0 || sync.atomic_load(&r.owners.slot.poisoned) != 0 { break }
	}
}

@(test)
a_stop_at_the_final_check_denies_a_good_answer :: proc(t: ^testing.T) {
	// Probe calls: the loop probes each pass and once more before success.
	probes := 0
	for at in 1 ..= 500 {
		r := Run{owners = &run_owners[6], fx = {behavior = .Trust}, stops = {at = at, stop = .Revoked}}
		run(t, &r, small(), 3000)
		if !r.primary { break }
		if r.op == .Ok { probes = at; expect_clean(t, &r); break }
		testing.expect(t, r.op == .Revoked && r.verdict != .Trusted)
		expect_clean(t, &r)
		if sync.atomic_load(&r.owners.slot.busy) != 0 || sync.atomic_load(&r.owners.slot.poisoned) != 0 { break }
	}
	testing.expect(t, probes > 1) // late stops are the ones that let it through
}

@(test)
bad_replies_and_crashes_fail_closed :: proc(t: ^testing.T) {
	for b in ([?]Behavior{.Junk, .Extra, .Wrong_Generation, .Crash}) {
		r := Run{owners = &run_owners[7], fx = {behavior = b}}
		run(t, &r, small(), 3000)
		if !r.primary { break }
		testing.expectf(t, r.op == .Failed && r.verdict != .Trusted, "behavior %v op %v", b, r.op)
		expect_clean(t, &r)
		if sync.atomic_load(&r.owners.slot.busy) != 0 || sync.atomic_load(&r.owners.slot.poisoned) != 0 { break }
	}
}

@(test)
real_evaluator_denies_a_non_certificate :: proc(t: ^testing.T) {
	r := Run{owners = &run_owners[8], fx = {behavior = .Real_Evaluator}}
	run(t, &r, small(), 5000)
	testing.expect(t, r.op == .Ok && r.verdict == .Denied)
	expect_clean(t, &r)
}

// The primary result is latched before recovery can change the slot.
@(private = "file")
fixture_release_complete :: proc(slot: ^Trust_Slot, ch: ^Trust_Child, teardown_ok: bool) -> bool {
	return teardown_ok && ch.cleanup_ok && ch.cleanup_ns <= TRUST_CLEANUP_NS &&
		ch.state == .Done && ch.pid == 0 && ch.fd == -1 &&
		sync.atomic_load(&slot.busy) == 0 && slot.retained == 0 && sync.atomic_load(&slot.poisoned) == 0
}

@(test)
fixture_release_requires_every_ownership_invariant :: proc(t: ^testing.T) {
	slot: Trust_Slot
	ch := Trust_Child{state = .Done, fd = -1, cleanup_ok = true}
	testing.expect(t, fixture_release_complete(&slot, &ch, true))
	sync.atomic_store(&slot.busy, 1)
	testing.expect(t, !fixture_release_complete(&slot, &ch, true))
	sync.atomic_store(&slot.busy, 0)
	slot.retained = 42
	testing.expect(t, !fixture_release_complete(&slot, &ch, true))
	slot.retained = 0
	sync.atomic_store(&slot.poisoned, 1)
	testing.expect(t, !fixture_release_complete(&slot, &ch, true))
	sync.atomic_store(&slot.poisoned, 0)
	ch.cleanup_ns = TRUST_CLEANUP_NS + 1
	testing.expect(t, !fixture_release_complete(&slot, &ch, true))
	ch.cleanup_ns = 0
	testing.expect(t, !fixture_release_complete(&slot, &ch, false))
}

@(private = "file")
finish_explicit_teardown :: proc(sc: Scenario, ch: ^Trust_Child) -> bool {
	slot := &sc.owners.slot
	pid := ch.pid
	teardown_ok := sc.ops.teardown(sc.ops.ctx, slot, ch)
	primary := fixture_release_complete(slot, ch, teardown_ok)
	if !primary && pid > 0 && sync.atomic_load(&slot.busy) == 1 && slot.retained == pid && sync.atomic_load(&slot.poisoned) == 0 {
		recover_retained(slot, pid, sc.ops.drain)
	}
	return primary
}

@(private = "file")
Saturation :: struct {
	first, refused, released_a, second, repeat_kept_b, released_b, repeat_b: bool,
}

// A, a refused contender, then B on the released slot, with repeated teardowns.
@(private = "file")
saturation_scenario :: proc(sc: Scenario, fx: ^Fixture) -> (out: Saturation) {
	slot := &sc.owners.slot
	a, b: Trust_Child
	out.first = fixture_acquire(sc, &a, fx)
	if !out.first { return }
	contender := Fixture{fail_launch = true}
	trust_child_init(&b)
	result := sc.ops.prepare(sc.ops.ctx, slot, &b, &contender)
	out.refused = result == .Failed && contender.launches == 0 &&
		!contender.acquired.has_pid && !contender.acquired.has_fd && b.fd == -1
	if !out.refused {
		fixture_rollback(sc, &contender, result, Acquisition{pid = a.pid, fd = a.fd, has_pid = true, has_fd = true})
	}
	out.released_a = finish_explicit_teardown(sc, &a)
	if !out.released_a || !out.refused { return }
	out.second = fixture_acquire(sc, &b, fx)
	if !out.second { return }
	// Repeated close must not release a later owner's reservation.
	out.repeat_kept_b = sc.ops.teardown(sc.ops.ctx, slot, &a) && sync.atomic_load(&slot.busy) == 1
	out.released_b = finish_explicit_teardown(sc, &b)
	if !out.released_b { return }
	out.repeat_b = sc.ops.teardown(sc.ops.ctx, slot, &b) && sync.atomic_load(&slot.busy) == 0
	return
}

// lifetime: retained children keep these owners if a teardown misses its bound.
@(private = "file")
saturation_owners: Owner_Slots

// lifetime: this record survives a handoff that neither slot could take.
@(private = "file")
saturation_fixture: Fixture

@(test)
slot_saturates_without_queueing_and_is_reusable :: proc(t: ^testing.T) {
	saturation_fixture.behavior = .Stall
	got := saturation_scenario({ops = native_harness(), owners = &saturation_owners}, &saturation_fixture)
	testing.expect_value(t, got, Saturation{true, true, true, true, true, true, true})
	testing.expect_value(t, saturation_fixture.launches, 2)
}

@(test)
launch_failure_and_missing_launcher_release_everything :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx := Fixture{fail_launch = true}
	ch: Trust_Child
	trust_child_init(&ch)
	testing.expect_value(t, trust_prepare(&slot, &ch, launch, &fx), Op.Failed)
	testing.expect_value(t, fx.launches, 1)
	testing.expect(t, ch.state == .Empty && ch.fd == -1 && sync.atomic_load(&slot.busy) == 0)
	testing.expect_value(t, trust_prepare(&slot, &ch, nil, nil), Op.Failed)
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
}

@(private = "file")
Expiry :: struct {
	accepted, primary: bool,
	op:                Op,
	stop_calls:        int,
	pid:               c.int,
}

// One reservation aged past its time to live, then exchanged.
@(private = "file")
expiry_scenario :: proc(sc: Scenario, fx: ^Fixture, req: []u8) -> (out: Expiry) {
	ch: Trust_Child
	out.accepted = fixture_acquire(sc, &ch, fx)
	if !out.accepted { return }
	slot := &sc.owners.slot
	out.pid = ch.pid
	ch.prepared_ns -= TRUST_PREPARED_TTL_NS + 1
	s: Stops
	_, out.op = sc.ops.exchange(sc.ops.ctx, slot, &ch, req, {ctx = &s, probe = probe, end_ns = tick_ns() + 3 * SECOND_NS})
	out.stop_calls = s.calls
	out.primary = fixture_release_complete(slot, &ch, ch.cleanup_ok)
	if !out.primary && sync.atomic_load(&slot.busy) == 1 && slot.retained == out.pid && sync.atomic_load(&slot.poisoned) == 0 {
		recover_retained(slot, out.pid, sc.ops.drain)
	}
	return
}

// lifetime: these owners survive a missed expiry teardown.
@(private = "file")
expiry_owners: Owner_Slots

// lifetime: this record survives a handoff that neither slot could take.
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
	expiry_fixture.behavior = .Trust
	got := expiry_scenario({ops = native_harness(), owners = &expiry_owners}, &expiry_fixture, req)
	testing.expect(t, got.accepted && got.primary)
	testing.expect_value(t, got.op, Op.Failed)
	testing.expect_value(t, got.stop_calls, 0) // no effect happened
	slot := &expiry_owners.slot
	testing.expect_value(t, sync.atomic_load(&slot.busy), u32(0))
	if got.primary && sync.atomic_load(&slot.poisoned) == 0 {
		status: c.int
		result := c_waitpid(got.pid, &status, WNOHANG)
		err := c_errno_loc()^
		testing.expect(t, exact_child_is_absent(result, err))
	}
}

// Move only an actually prepared child into the retained slot. The caller
// retains ownership of the channel and closes it after supervision.
@(private = "file")
retain_prepared_fixture :: proc(slot: ^Trust_Slot, ch: ^Trust_Child) -> bool {
	if ch.state != .Prepared || ch.pid <= 0 || ch.fd < 0 || slot.retained != 0 || sync.atomic_load(&slot.busy) != 1 || sync.atomic_load(&slot.poisoned) != 0 { return false }
	slot.retained = ch.pid
	sync.atomic_store(&slot.violation, 1) // a retained PID is a missed bound, and the latch stays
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
	testing.expect(t, slot.retained == 0 && sync.atomic_load(&slot.violation) == 0 && ch.pid == 0 && ch.fd == 0)
}

// lifetime: these slots persist even if every bounded drain attempt misses.
@(private = "file")
retained_fixture_owners: Owner_Slots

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
		if sync.atomic_load(&slot.busy) != 1 || slot.retained != pid || pid <= 0 || sync.atomic_load(&slot.poisoned) != 0 { return false }
		if ops.probe(ops.ctx, slot) {
			return sync.atomic_load(&slot.busy) == 0 && slot.retained == 0 && sync.atomic_load(&slot.poisoned) == 0
		}
		if sync.atomic_load(&slot.busy) != 1 || slot.retained != pid || sync.atomic_load(&slot.poisoned) != 0 { return false }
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
Drain_Record :: struct { calls, delays, signals, reap_at, poison_at, eintr_at, limit: int, bad: bool, pid: c.int, false_reap, leave_busy: bool }

@(private = "file")
record_drain :: proc(ctx: rawptr, slot: ^Trust_Slot) -> bool {
	r := (^Drain_Record)(ctx)
	r.calls += 1
	if r.calls > r.limit || slot.retained != r.pid {
		r.bad = true
		slot.retained = 0
		sync.atomic_store(&slot.busy, 1)
		sync.atomic_store(&slot.poisoned, 1)
		sync.atomic_store(&slot.violation, 1)
		return false
	}
	if r.calls == r.poison_at { slot.retained = 0; sync.atomic_store(&slot.poisoned, 1); sync.atomic_store(&slot.violation, 1); return false }
	if r.calls == r.reap_at {
		slot.retained = 0
		if !r.leave_busy { sync.atomic_store(&slot.busy, 0) }
		return !r.false_reap
	}
	if r.calls != r.eintr_at { r.signals += 1 } // the supervisor signals only after a live wait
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
	testing.expect(t, r.bad && r.calls == 2 && sync.atomic_load(&slot.busy) == 1 && slot.retained == 0 && sync.atomic_load(&slot.poisoned) == 1 && sync.atomic_load(&slot.violation) == 1)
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
			testing.expect(t, r.calls == 601 && sync.atomic_load(&slot.busy) == 1 && slot.retained == 42)
		} else {
			testing.expect(t, r.calls == reap_at && sync.atomic_load(&slot.busy) == 0 && slot.retained == 0)
		}
	}
	slot := Trust_Slot{busy = 1, retained = 42}
	r := Drain_Record{poison_at = 2, limit = 2, pid = 42}
	// lifetime: the test owns r until the injected operations finish.
	ops := Drain_Ops{ctx = &r, probe = record_drain, delay = record_delay}
	testing.expect(t, !drain_pass(&slot, 42, 200, ops))
	recover_retained(&slot, 42, ops)
	testing.expect(t, r.calls == 2 && !r.bad && sync.atomic_load(&slot.poisoned) == 1 && sync.atomic_load(&slot.violation) == 1 && slot.retained == 0 && sync.atomic_load(&slot.busy) == 1)

	lost_slot := Trust_Slot{busy = 1, retained = 42}
	lost := Drain_Record{poison_at = 202, limit = 202, pid = 42}
	// lifetime: lost is owned by this test for the entire recovery sequence.
	lost_ops := Drain_Ops{ctx = &lost, probe = record_drain, delay = record_delay}
	testing.expect(t, !drain_pass(&lost_slot, 42, 201, lost_ops))
	recover_retained(&lost_slot, 42, lost_ops)
	testing.expect(t, lost.calls == 202 && !lost.bad && sync.atomic_load(&lost_slot.busy) == 1 && lost_slot.retained == 0 && sync.atomic_load(&lost_slot.poisoned) == 1 && sync.atomic_load(&lost_slot.violation) == 1)
}

@(private = "file")
Retention :: struct {
	accepted, retained, refused, closed, primary: bool,
}

// Retains one checked child, refuses a contender, closes the channel and drains.
@(private = "file")
retention_scenario :: proc(sc: Scenario, fx: ^Fixture) -> (out: Retention) {
	slot := &sc.owners.slot
	ch: Trust_Child
	out.accepted = fixture_acquire(sc, &ch, fx)
	if !out.accepted { return }
	if !retain_prepared_fixture(slot, &ch) {
		_ = finish_explicit_teardown(sc, &ch)
		return
	}
	pid := slot.retained
	reaped := sc.ops.drain.probe(sc.ops.drain.ctx, slot)
	out.retained = !reaped && slot.retained == pid && sync.atomic_load(&slot.busy) == 1 && sync.atomic_load(&slot.poisoned) == 0 && sync.atomic_load(&slot.violation) == 1
	if out.retained {
		contender := Fixture{fail_launch = true}
		other: Trust_Child
		trust_child_init(&other)
		result := sc.ops.prepare(sc.ops.ctx, slot, &other, &contender)
		out.refused = result == .Failed && contender.launches == 0 &&
			!contender.acquired.has_pid && !contender.acquired.has_fd &&
			other.pid == 0 && other.fd == -1 && slot.retained == pid && sync.atomic_load(&slot.busy) == 1
		if !out.refused {
			fixture_rollback(sc, &contender, result, Acquisition{pid = pid, fd = ch.fd, has_pid = true, has_fd = true})
		}
	}
	fd := ch.fd
	ch.fd = -1
	out.closed = sc.ops.close(sc.ops.ctx, fd)
	// drain_pass refuses a released, replaced or poisoned identity unprobed.
	out.primary = drain_pass(slot, pid, 200, sc.ops.drain)
	if !out.primary { recover_retained(slot, pid, sc.ops.drain) }
	return
}

// lifetime: this record survives a handoff that neither slot could take.
@(private = "file")
retained_fixture: Fixture

@(test)
unreaped_child_keeps_its_slot_until_reaped :: proc(t: ^testing.T) {
	retained_fixture.behavior = .Stall
	got := retention_scenario({ops = native_harness(), owners = &retained_fixture_owners}, &retained_fixture)
	testing.expect_value(t, got, Retention{true, true, true, true, true})
	testing.expect_value(t, retained_fixture.launches, 1)
	slot := &retained_fixture_owners.slot
	testing.expect(t, sync.atomic_load(&slot.busy) == 0 && slot.retained == 0 && sync.atomic_load(&slot.violation) == 1)
}

// ---------------------------------------------------------------- recorded

@(private = "file")
Conflict :: enum { None, Other_Retained, Same_Retained, Poisoned, Released }

// One scripted prepare: what was acquired and what is reported.
@(private = "file")
Report :: struct {
	result:   Op,
	state:    Child_State,
	pid, fd:  c.int,
	got:      Acquisition,
	conflict: Conflict,
}

@(private = "file")
GOOD_A :: Report{result = .Ok, state = .Prepared, pid = 42, fd = 7, got = {pid = 42, fd = 7, has_pid = true, has_fd = true}}
@(private = "file")
GOOD_B :: Report{result = .Ok, state = .Prepared, pid = 43, fd = 8, got = {pid = 43, fd = 8, has_pid = true, has_fd = true}}
@(private = "file")
REFUSED :: Report{result = .Failed}

@(private = "file")
Harness_Record :: struct {
	reports:                       [3]Report,
	prepares, exchanges:           int,
	closes, drains, spare_drains:  int,
	closed:                        [4]c.int,
	drained:                       [4]c.int,
	expired, close_fails:          bool,
	spare:                         ^Trust_Slot,
	retained:                      Drain_Record,
	teardowns:                     int,
	first:                         Primary_State, // as the first teardown found it
}

// The slot under test and the child a teardown was asked to release.
@(private = "file")
Primary_State :: struct {
	busy, poisoned:    u32,
	retained, pid, fd: c.int,
	state:             Child_State,
}

@(private = "file")
note_close :: proc(r: ^Harness_Record, fd: c.int) {
	if r.closes < len(r.closed) { r.closed[r.closes] = fd }
	r.closes += 1
}

@(private = "file")
note_drain :: proc(r: ^Harness_Record, pid: c.int) {
	if r.drains < len(r.drained) { r.drained[r.drains] = pid }
	r.drains += 1
}

@(private = "file")
record_prepare :: proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child, fx: ^Fixture) -> Op {
	r := (^Harness_Record)(ctx)
	if r.prepares >= len(r.reports) { r.prepares += 1; return .Failed }
	rep := r.reports[r.prepares]
	r.prepares += 1
	fx.acquired = rep.got
	if rep.result == .Ok { sync.atomic_store(&slot.busy, 1) }
	if rep.result == .Ok || rep.got.has_pid || rep.got.has_fd {
		ch.state, ch.pid, ch.fd, ch.prepared_ns = rep.state, rep.pid, rep.fd, tick_ns()
	}
	switch rep.conflict {
	case .None:
	case .Other_Retained: slot.retained = 99
	case .Same_Retained:  slot.retained = rep.got.pid
	case .Poisoned:       sync.atomic_store(&slot.poisoned, 1)
	case .Released:       sync.atomic_store(&slot.busy, 0)
	}
	return rep.result
}

// The ownership effects of trust_teardown, without a process or descriptor.
@(private = "file")
record_teardown :: proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child) -> bool {
	r := (^Harness_Record)(ctx)
	if r.teardowns == 0 { r.first = {sync.atomic_load(&slot.busy), sync.atomic_load(&slot.poisoned), slot.retained, ch.pid, ch.fd, ch.state} }
	r.teardowns += 1
	if ch.state == .Empty { return true }
	if ch.state == .Done { return ch.cleanup_ok }
	if ch.fd >= 0 { note_close(r, ch.fd) }
	if ch.pid != 0 { note_drain(r, ch.pid) }
	ch.fd, ch.pid, ch.state, ch.cleanup_ok = -1, 0, .Done, true
	sync.atomic_store(&slot.busy, 0)
	return true
}

@(private = "file")
record_exchange :: proc(ctx: rawptr, slot: ^Trust_Slot, ch: ^Trust_Child, req: []u8, stop: Trust_Stop) -> (Trust_Verdict, Op) {
	r := (^Harness_Record)(ctx)
	r.exchanges += 1
	r.expired = tick_ns() - ch.prepared_ns >= TRUST_PREPARED_TTL_NS
	_ = record_teardown(ctx, slot, ch)
	return .Failed, .Failed
}

@(private = "file")
record_close :: proc(ctx: rawptr, fd: c.int) -> bool {
	r := (^Harness_Record)(ctx)
	note_close(r, fd)
	return !r.close_fails
}

@(private = "file")
record_probe :: proc(ctx: rawptr, slot: ^Trust_Slot) -> bool {
	r := (^Harness_Record)(ctx)
	if slot != r.spare { return record_drain(&r.retained, slot) }
	note_drain(r, slot.retained)
	r.spare_drains += 1
	slot.retained = 0
	sync.atomic_store(&slot.busy, 0)
	return true
}

@(private = "file")
record_no_delay :: proc(ctx: rawptr) {}

// lifetime: the caller owns r and owners for every use of the returned scenario.
@(private = "file")
recorded :: proc(r: ^Harness_Record, owners: ^Owner_Slots) -> Scenario {
	r.spare = &owners.spare
	return {
		ops = {
			ctx = r, prepare = record_prepare, exchange = record_exchange, teardown = record_teardown,
			close = record_close, drain = {ctx = r, probe = record_probe, delay = record_no_delay},
		},
		owners = owners,
	}
}

@(private = "file")
Caller :: enum { Run, Expiry, Saturate_A, Saturate_B, Retain }

// Malformed successes and partial acquisitions through every caller.
@(test)
every_caller_rolls_back_exactly_what_it_acquired :: proc(t: ^testing.T) {
	Row :: struct {
		name:          string,
		report:        Report,
		closes:        int, // of descriptor 7
		drains, spare: int, // drains of PID 42
		close_fails:   bool,
	}
	got := GOOD_A.got
	rows := [?]Row{
		{"zero pid", {result = .Ok, state = .Prepared, pid = 0, fd = 7, got = got}, 1, 1, 0, false},
		{"wrong pid", {result = .Ok, state = .Prepared, pid = 43, fd = 7, got = got}, 1, 1, 0, false},
		{"wrong fd", {result = .Ok, state = .Prepared, pid = 42, fd = 8, got = got}, 1, 1, 0, false},
		{"wrong state", {result = .Ok, state = .Claimed, pid = 42, fd = 7, got = got}, 1, 1, 0, false},
		{"close error", {result = .Ok, state = .Claimed, pid = 42, fd = 7, got = got}, 1, 1, 0, true},
		{"failed result", {result = .Failed, state = .Prepared, pid = 42, fd = 7, got = got, conflict = .Released}, 1, 1, 1, false},
		{"descriptor only", {result = .Ok, state = .Prepared, pid = 42, fd = 7, got = {fd = 7, has_fd = true}}, 1, 0, 0, false},
		{"child only", {result = .Ok, state = .Prepared, pid = 42, fd = 7, got = {pid = 42, has_pid = true}}, 0, 1, 0, false},
		{"nothing", {result = .Ok, state = .Prepared, pid = 42, fd = 7}, 0, 0, 0, false},
		{"refused", REFUSED, 0, 0, 0, false},
		{"other retained", {result = .Ok, state = .Prepared, pid = 42, fd = 7, got = got, conflict = .Other_Retained}, 1, 1, 1, false},
		{"poisoned", {result = .Ok, state = .Prepared, pid = 42, fd = 7, got = got, conflict = .Poisoned}, 1, 1, 1, false},
		{"released", {result = .Ok, state = .Prepared, pid = 42, fd = 7, got = got, conflict = .Released}, 1, 1, 1, false},
	}
	for row in rows {
		for caller in Caller {
			owners: Owner_Slots
			r := Harness_Record{close_fails = row.close_fails}
			r.retained = {pid = 42, limit = 1000, reap_at = 1}
			// lifetime: r and owners outlive the synchronous scenario below.
			sc := recorded(&r, &owners)
			fx: Fixture
			switch caller {
			case .Run:
				r.reports[0] = row.report
				run := Run{owners = &owners}
				run_scenario(sc, &run, nil, 1000)
				testing.expectf(t, !run.accepted, "%s %v accepted", row.name, caller)
				fx = run.fx // the Run caller keeps its own record
			case .Expiry:
				r.reports[0] = row.report
				testing.expectf(t, !expiry_scenario(sc, &fx, nil).accepted, "%s %v accepted", row.name, caller)
			case .Saturate_A:
				r.reports[0] = row.report
				testing.expectf(t, saturation_scenario(sc, &fx) == Saturation{}, "%s %v went on", row.name, caller)
			case .Saturate_B:
				r.reports = {GOOD_B, REFUSED, row.report}
				out := saturation_scenario(sc, &fx)
				testing.expectf(t, out == Saturation{first = true, refused = true, released_a = true}, "%s %v %v", row.name, caller, out)
			case .Retain:
				r.reports[0] = row.report
				testing.expectf(t, retention_scenario(sc, &fx) == Retention{}, "%s %v went on", row.name, caller)
			}
			// Saturate_B first runs a good A, closed and drained by its teardown.
			before := 1 if caller == .Saturate_B else 0
			testing.expectf(t, r.exchanges == 0, "%s %v exchanged", row.name, caller)
			testing.expectf(t, r.prepares == (3 if caller == .Saturate_B else 1), "%s %v prepares %d", row.name, caller, r.prepares)
			testing.expectf(t, r.closes == before + row.closes, "%s %v closes %d", row.name, caller, r.closes)
			testing.expectf(t, r.drains == before + row.drains, "%s %v drains %d", row.name, caller, r.drains)
			testing.expectf(t, r.spare_drains == row.spare, "%s %v spare %d", row.name, caller, r.spare_drains)
			if row.closes == 1 { testing.expect_value(t, r.closed[before], c.int(7)) }
			if row.drains == 1 { testing.expect_value(t, r.drained[before], c.int(42)) }
			testing.expect(t, !fx.acquired.has_pid && !fx.acquired.has_fd)
			slot := &owners.slot
			switch row.report.conflict {
			case .Other_Retained: testing.expect(t, sync.atomic_load(&slot.busy) == 1 && slot.retained == 99)
			case .Poisoned:       testing.expect(t, sync.atomic_load(&slot.busy) == 1 && sync.atomic_load(&slot.poisoned) == 1)
			case .None, .Released: testing.expect(t, sync.atomic_load(&slot.busy) == 0 && slot.retained == 0)
			case .Same_Retained:  testing.expect(t, false)
			}
			testing.expect(t, sync.atomic_load(&owners.spare.busy) == 0 && owners.spare.retained == 0)
		}
	}
}

// A contender that is wrongly admitted is released by what it acquired. The
// holder keeps its reservation until its own teardown.
@(test)
an_unexpected_contender_leaves_the_holder_its_reservation :: proc(t: ^testing.T) {
	Row :: struct {
		report:      Report,
		own:         bool, // the contender acquired 43 and descriptor 8
		close_fails: bool,
	}
	rows := [?]Row{
		{GOOD_B, true, false},
		{GOOD_B, true, true},
		{{result = .Ok, state = .Prepared, pid = 42, fd = 7}, false, false},
	}
	for row in rows {
		owners: Owner_Slots
		r := Harness_Record{reports = {0 = GOOD_A, 1 = row.report}, close_fails = row.close_fails}
		// lifetime: r and owners outlive the synchronous scenario.
		fx: Fixture
		out := saturation_scenario(recorded(&r, &owners), &fx)
		testing.expect_value(t, out, Saturation{first = true, released_a = true})
		testing.expect_value(t, r.first, Primary_State{busy = 1, pid = 42, fd = 7, state = .Prepared})
		testing.expect(t, r.prepares == 2 && r.exchanges == 0 && r.teardowns == 1)
		if row.own {
			testing.expect(t, r.closes == 2 && r.closed[0] == 8 && r.closed[1] == 7)
			testing.expect(t, r.drains == 2 && r.drained[0] == 43 && r.drained[1] == 42 && r.spare_drains == 1)
		} else {
			testing.expect(t, r.closes == 1 && r.closed[0] == 7)
			testing.expect(t, r.drains == 1 && r.drained[0] == 42 && r.spare_drains == 0)
		}
		testing.expect(t, sync.atomic_load(&owners.slot.busy) == 0 && owners.slot.retained == 0 && sync.atomic_load(&owners.slot.poisoned) == 0)
		testing.expect(t, sync.atomic_load(&owners.spare.busy) == 0 && owners.spare.retained == 0)
	}
}

// A child the slot already retains is drained there and never a second time.
@(test)
a_retained_child_is_not_supervised_twice :: proc(t: ^testing.T) {
	owners: Owner_Slots
	rep := GOOD_A
	rep.conflict = .Same_Retained
	r := Harness_Record{reports = {0 = rep}}
	r.retained = {pid = 42, limit = 1, reap_at = 1}
	// lifetime: r and owners outlive the synchronous scenario.
	fx: Fixture
	ch: Trust_Child
	testing.expect(t, !fixture_acquire(recorded(&r, &owners), &ch, &fx))
	testing.expect(t, r.closes == 1 && r.drains == 0 && r.spare_drains == 0 && r.retained.calls == 1)
	testing.expect(t, sync.atomic_load(&owners.slot.busy) == 0 && sync.atomic_load(&owners.spare.busy) == 0 && !fx.acquired.has_pid)
}

// Descriptor zero is a real descriptor: it is closed like any other.
@(test)
a_refused_handoff_closes_descriptor_zero :: proc(t: ^testing.T) {
	owners: Owner_Slots
	r := Harness_Record{reports = {0 = {result = .Ok, state = .Claimed, pid = 42, got = {pid = 42, has_pid = true, has_fd = true}}}}
	// lifetime: r and owners outlive the synchronous scenario.
	fx: Fixture
	ch: Trust_Child
	testing.expect(t, !fixture_acquire(recorded(&r, &owners), &ch, &fx))
	testing.expect(t, r.closes == 1 && r.closed[0] == 0 && r.drains == 1 && r.drained[0] == 42)
}

@(test)
valid_handoffs_expire_once_and_reuse_the_slot :: proc(t: ^testing.T) {
	{
		owners: Owner_Slots
		r := Harness_Record{reports = {0 = GOOD_A}}
		// lifetime: r and owners outlive the synchronous scenario.
		fx: Fixture
		out := expiry_scenario(recorded(&r, &owners), &fx, nil)
		testing.expect(t, out.accepted && out.primary && out.pid == 42)
		testing.expect(t, r.exchanges == 1 && r.expired && r.closes == 1 && r.drains == 1)
	}
	owners: Owner_Slots
	r := Harness_Record{reports = {GOOD_A, REFUSED, GOOD_B}}
	// lifetime: r and owners outlive the synchronous scenario.
	fx: Fixture
	out := saturation_scenario(recorded(&r, &owners), &fx)
	testing.expect_value(t, out, Saturation{true, true, true, true, true, true, true})
	testing.expect(t, r.prepares == 3 && r.closes == 2 && r.drains == 2)
	testing.expect(t, r.drained[0] == 42 && r.drained[1] == 43)
}

// The primary drain ends at probe 201; only the scenario's own recovery reaches
// 202 or 402, and 601 is the last probe it ever makes.
@(test)
retention_recovers_or_stays_within_its_probe_bounds :: proc(t: ^testing.T) {
	Row :: struct {
		reap_at, lost_at, eintr_at: int,
		calls, signals:             int,
		out:                        Retention,
		busy, poisoned:             u32,
	}
	rows := [?]Row{
		{reap_at = 50, calls = 50, signals = 49, out = {true, true, true, true, true}},
		{reap_at = 202, calls = 202, signals = 201, out = {true, true, true, true, false}},
		{reap_at = 402, calls = 402, signals = 401, out = {true, true, true, true, false}},
		{calls = 601, signals = 601, out = {true, true, true, true, false}, busy = 1},
		{reap_at = 1, calls = 1, out = {accepted = true, closed = true}},
		{lost_at = 1, calls = 1, out = {accepted = true, closed = true}, busy = 1, poisoned = 1},
		{lost_at = 202, calls = 202, signals = 201, out = {true, true, true, true, false}, busy = 1, poisoned = 1},
		{reap_at = 2, eintr_at = 1, calls = 2, out = {true, true, true, true, true}},
	}
	for row in rows {
		for close_fails in ([?]bool{false, true}) {
			owners: Owner_Slots
			r := Harness_Record{reports = {0 = GOOD_A, 1 = REFUSED}, close_fails = close_fails}
			r.retained = {pid = 42, limit = 601, reap_at = row.reap_at, poison_at = row.lost_at, eintr_at = row.eintr_at}
			// lifetime: r and owners outlive the synchronous scenario.
			fx: Fixture
			out := retention_scenario(recorded(&r, &owners), &fx)
			want := row.out
			want.closed = !close_fails
			testing.expect_value(t, out, want)
			testing.expect_value(t, r.retained.calls, row.calls)
			testing.expect_value(t, r.retained.signals, row.signals)
			testing.expect(t, !r.retained.bad && r.closes == 1 && r.closed[0] == 7 && r.spare_drains == 0)
			slot := &owners.slot
			testing.expect_value(t, sync.atomic_load(&slot.busy), row.busy)
			testing.expect_value(t, sync.atomic_load(&slot.poisoned), row.poisoned)
			testing.expect_value(t, sync.atomic_load(&slot.violation), u32(1)) // latched through release
		}
	}
}

// A contender that gets through is rolled back on its own, beside the retained child.
@(test)
an_unexpected_contender_is_cleaned_up_without_disturbing_the_retained_child :: proc(t: ^testing.T) {
	owners: Owner_Slots
	r := Harness_Record{reports = {0 = GOOD_A, 1 = GOOD_B}}
	r.retained = {pid = 42, limit = 601, reap_at = 3}
	// lifetime: r and owners outlive the synchronous scenario.
	fx: Fixture
	out := retention_scenario(recorded(&r, &owners), &fx)
	testing.expect_value(t, out, Retention{accepted = true, retained = true, closed = true, primary = true})
	testing.expect(t, r.closes == 2 && r.closed[0] == 8 && r.closed[1] == 7)
	testing.expect(t, r.spare_drains == 1 && r.drained[0] == 43 && r.retained.calls == 3)
	testing.expect(t, sync.atomic_load(&owners.slot.busy) == 0 && sync.atomic_load(&owners.spare.busy) == 0 && sync.atomic_load(&owners.spare.violation) == 1)
}
