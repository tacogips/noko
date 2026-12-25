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
		for { _ = c_poll(nil, 0, 1000) }
	}
	if fx == .Crash { return 3 }
	if fx == .Real_Evaluator { return trust_child_serve(fd) }
	buf := make([]u8, TRUST_REQUEST_MAX + 1)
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
		for { _ = c_poll(nil, 0, 1000) }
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
		for fd in 3 ..< 1024 {
			if c.int(fd) != child_fd { _ = c_close(c.int(fd)) }
		}
		t_exit(child_main(fx.behavior, child_fd))
	}
	return pid, true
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
	slot:    Trust_Slot,
	ch:      Trust_Child,
	fx:      Fixture,
	stops:   Stops,
	verdict: Trust_Verdict,
	op:      Op,
	pid:     c.int,
	elapsed: i64,
}

@(private = "file")
run :: proc(t: ^testing.T, r: ^Run, certs: [][]u8, window_ms: i64) {
	trust_child_init(&r.ch)
	testing.expect_value(t, trust_prepare(&r.slot, &r.ch, launch, &r.fx), Op.Ok)
	r.pid = r.ch.pid
	req, ok, _ := trust_request_make(ID, certs, context.allocator)
	testing.expect(t, ok)
	defer trust_request_free(req, context.allocator)
	began := tick_ns()
	stop := Trust_Stop{ctx = &r.stops, probe = probe, end_ns = began + window_ms * MS_TO_NS}
	r.verdict, r.op = trust_exchange(&r.slot, &r.ch, ID, req, stop)
	r.elapsed = tick_ns() - began
}

// Every run must leave no descriptor, child or reservation behind.
@(private = "file")
expect_clean :: proc(t: ^testing.T, r: ^Run) {
	testing.expect_value(t, r.ch.fd, c.int(-1))
	testing.expect_value(t, r.ch.pid, c.int(0))
	testing.expect(t, r.ch.cleanup_ok)
	testing.expect(t, r.ch.cleanup_ns <= TRUST_CLEANUP_NS)
	testing.expect_value(t, r.slot.busy, u32(0))
	status: c.int
	testing.expect_value(t, c_waitpid(r.pid, &status, WNOHANG), c.int(-1)) // reaped by exact PID
}

@(private = "file")
small :: proc() -> [][]u8 {
	chain := make([][]u8, 2, context.temp_allocator)
	chain[0] = make([]u8, 40, context.temp_allocator)
	chain[1] = make([]u8, 60, context.temp_allocator)
	return chain
}

@(test)
matching_reply_and_clean_exit_are_accepted :: proc(t: ^testing.T) {
	r := Run{fx = {behavior = .Trust}}
	run(t, &r, small(), 3000)
	testing.expect(t, r.op == .Ok && r.verdict == .Trusted)
	testing.expect_value(t, r.fx.launches, 1)
	expect_clean(t, &r)
}

@(test)
denial_is_a_verdict_not_a_failure :: proc(t: ^testing.T) {
	r := Run{fx = {behavior = .Deny}}
	run(t, &r, small(), 3000)
	testing.expect(t, r.op == .Ok && r.verdict == .Denied)
	expect_clean(t, &r)
}

@(test)
stalled_reply_times_out_and_the_child_is_reaped :: proc(t: ^testing.T) {
	r := Run{fx = {behavior = .Stall}}
	run(t, &r, small(), 120)
	testing.expect(t, r.op == .Timeout && r.verdict != .Trusted)
	testing.expect(t, r.elapsed >= 100 * MS_TO_NS && r.elapsed < 120 * MS_TO_NS + TRUST_CLEANUP_NS + 300 * MS_TO_NS)
	expect_clean(t, &r)
}

@(test)
stalled_send_of_a_large_chain_times_out :: proc(t: ^testing.T) {
	big := make([][]u8, 1, context.temp_allocator)
	big[0] = make([]u8, 900_000, context.temp_allocator) // larger than the socket buffers
	r := Run{fx = {behavior = .Stall}}
	run(t, &r, big, 120)
	testing.expect(t, r.op == .Timeout)
	expect_clean(t, &r)
}

@(test)
stalled_exit_after_a_reply_times_out :: proc(t: ^testing.T) {
	r := Run{fx = {behavior = .Exit_Stall}}
	run(t, &r, small(), 150)
	testing.expect(t, r.op == .Timeout && r.verdict != .Trusted)
	expect_clean(t, &r)
}

@(test)
each_stop_wins_and_interrupts_the_wait :: proc(t: ^testing.T) {
	for stop in ([?]Op{.Cancelled, .Revoked, .Timeout, .Clock}) {
		r := Run{fx = {behavior = .Stall}, stops = {at = 3, stop = stop}}
		run(t, &r, small(), 10_000)
		testing.expect_value(t, r.op, stop)
		testing.expect(t, r.verdict != .Trusted)
		testing.expect(t, r.elapsed < 1000 * MS_TO_NS) // nowhere near the window
		expect_clean(t, &r)
	}
}

@(test)
a_stop_at_the_final_check_denies_a_good_answer :: proc(t: ^testing.T) {
	// Probe calls: the loop probes each pass and once more before success.
	probes := 0
	for at in 1 ..= 500 {
		r := Run{fx = {behavior = .Trust}, stops = {at = at, stop = .Revoked}}
		run(t, &r, small(), 3000)
		if r.op == .Ok { probes = at; break }
		testing.expect(t, r.op == .Revoked && r.verdict != .Trusted)
		expect_clean(t, &r)
	}
	testing.expect(t, probes > 1) // late stops are the ones that let it through
}

@(test)
bad_replies_and_crashes_fail_closed :: proc(t: ^testing.T) {
	for b in ([?]Behavior{.Junk, .Extra, .Wrong_Generation, .Crash}) {
		r := Run{fx = {behavior = b}}
		run(t, &r, small(), 3000)
		testing.expectf(t, r.op == .Failed && r.verdict != .Trusted, "behavior %v op %v", b, r.op)
		expect_clean(t, &r)
	}
}

@(test)
real_evaluator_denies_a_non_certificate :: proc(t: ^testing.T) {
	r := Run{fx = {behavior = .Real_Evaluator}}
	run(t, &r, small(), 5000)
	testing.expect(t, r.op == .Ok && r.verdict == .Denied)
	expect_clean(t, &r)
}

@(test)
slot_saturates_without_queueing_and_is_reusable :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx := Fixture{behavior = .Stall}
	a, b: Trust_Child
	trust_child_init(&a)
	trust_child_init(&b)
	testing.expect_value(t, trust_prepare(&slot, &a, launch, &fx), Op.Ok)
	testing.expect_value(t, trust_prepare(&slot, &b, launch, &fx), Op.Failed)
	testing.expect_value(t, fx.launches, 1) // the refused request launched nothing
	testing.expect_value(t, b.fd, c.int(-1))
	testing.expect(t, trust_teardown(&slot, &a))
	// Repeated close must not release a later owner's reservation.
	testing.expect_value(t, trust_prepare(&slot, &b, launch, &fx), Op.Ok)
	testing.expect(t, trust_teardown(&slot, &a))
	testing.expect_value(t, slot.busy, u32(1))
	testing.expect(t, trust_teardown(&slot, &b))
	testing.expect(t, trust_teardown(&slot, &b))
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

@(test)
expired_reservation_is_refused_and_reaped :: proc(t: ^testing.T) {
	slot: Trust_Slot
	fx := Fixture{behavior = .Trust}
	ch: Trust_Child
	trust_child_init(&ch)
	testing.expect_value(t, trust_prepare(&slot, &ch, launch, &fx), Op.Ok)
	pid := ch.pid
	ch.prepared_ns -= TRUST_PREPARED_TTL_NS + 1
	req, _, _ := trust_request_make(ID, small(), context.allocator)
	defer trust_request_free(req, context.allocator)
	s: Stops
	_, op := trust_exchange(&slot, &ch, ID, req, {ctx = &s, probe = probe, end_ns = tick_ns() + 3 * SECOND_NS})
	testing.expect_value(t, op, Op.Failed)
	testing.expect_value(t, s.calls, 0) // no effect happened
	status: c.int
	testing.expect_value(t, c_waitpid(pid, &status, WNOHANG), c.int(-1))
	testing.expect_value(t, slot.busy, u32(0))
}

@(test)
unreaped_child_keeps_its_slot_until_reaped :: proc(t: ^testing.T) {
	// A live child stands in for one that teardown could not reap in time.
	slot: Trust_Slot
	fx := Fixture{behavior = .Stall}
	ch: Trust_Child
	trust_child_init(&ch)
	testing.expect_value(t, trust_prepare(&slot, &ch, launch, &fx), Op.Ok)
	pid := ch.pid
	ch.pid = 0 // the slot now owns the PID, as after a missed bound
	slot.retained = pid
	testing.expect(t, !trust_slot_reap(&slot)) // still alive, slot stays reserved
	testing.expect_value(t, slot.busy, u32(1))
	other: Trust_Child
	trust_child_init(&other)
	testing.expect_value(t, trust_prepare(&slot, &other, launch, &fx), Op.Failed) // never recycled
	testing.expect_value(t, fx.launches, 1)
	testing.expect(t, c_kill(pid, SIGKILL) == 0)
	freed := false
	for _ in 0 ..< 200 {
		if trust_slot_reap(&slot) { freed = true; break }
		_ = c_poll(nil, 0, 5)
	}
	testing.expect(t, freed && slot.busy == 0 && slot.retained == 0)
	_ = c_close(ch.fd)
}
