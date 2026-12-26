#+test
#+build darwin
package providertransport

// Offline tests of the dial boundary limits and the phase deadlines. They use
// the pinned client normalization, the real dial entry and a counting
// launcher. No resolution, connect, TLS or write is ever started.

import "core:mem"
import "core:sys/posix"
import "core:testing"
import "core:time"
import "../../vendor/odin-http-client/odin/http"

@(private = "file")
Probes :: struct {
	cancelled: int,
	revoked:   int,
	launches:  int,
	delay_ms:  int, // slept in the revoked callback
	delay_from:  int, // first revoked call that sleeps, zero sleeps on all
	cancel_from: int, // first cancelled call that answers true, zero never
	revoke_from: int, // first revoked call that answers true, zero never
	nested:      ^State, // the revoked callback enters it again with an empty buffer
	nested_write:   bool,
	nested_refused: bool,
	nested_busy:    bool, // the owner's flag right after the nested call returned
}

@(private = "file")
empty_call :: proc(st: ^State, write: bool) -> (int, http.Io_Status) {
	if write { return conn_write(st, nil) }
	return conn_read(st, nil)
}

@(private = "file")
p_cancelled :: proc(ctx: rawptr) -> bool {
	p := (^Probes)(ctx)
	p.cancelled += 1
	return p.cancel_from > 0 && p.cancelled >= p.cancel_from
}
@(private = "file")
p_revoked :: proc(ctx: rawptr) -> bool {
	p := (^Probes)(ctx)
	p.revoked += 1
	if st := p.nested; st != nil {
		n, status := empty_call(st, p.nested_write)
		p.nested_refused = n == 0 && status == .Error
		p.nested_busy = st.busy
	}
	if p.delay_ms > 0 && p.revoked >= p.delay_from { time.sleep(time.Duration(p.delay_ms) * time.Millisecond) }
	return p.revoke_from > 0 && p.revoked >= p.revoke_from
}
@(private = "file")
p_now :: proc(ctx: rawptr) -> i64 { return 0 }

@(private = "file")
p_launch :: proc(ctx: rawptr, child_fd, parent_fd: i32) -> (i32, bool) {
	(^Probes)(ctx).launches += 1
	return 0, false
}

// Opens a session with a turn of turn_ms. Counters start after open.
@(private = "file")
local_slot: Trust_Slot

@(private = "file")
open_checked :: proc(p: ^Probes, turn_ms: i64, allocator: mem.Allocator) -> (Handle, ^State, bool) {
	// lifetime: the calling test owns p and keeps it alive until release.
	h, status := open(.OpenAi, "", Control{ctx = p, cancelled = p_cancelled, revoked = p_revoked, now_ms = p_now, end_ms = turn_ms}, allocator)
	valid := status == .Ok && h != nil
	st := state_of(rawptr(h)) if valid else nil
	valid = valid && st != nil
	if !valid {
		if h != nil { release(&h) }
		return nil, nil, false
	}
	st.native.slot = &local_slot
	st.native.launch = p_launch
	st.native.launch_ctx = p
	return h, st, true
}

@(private = "file")
open_with :: proc(t: ^testing.T, p: ^Probes, turn_ms: i64) -> (Handle, ^State) {
	h, st, ok := open_checked(p, turn_ms, context.allocator)
	testing.expect(t, ok)
	return h, st
}

@(private = "file")
fail_session_allocation :: proc(data: rawptr, mode: mem.Allocator_Mode, size, align: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	if mode == .Alloc { (^int)(data)^ += 1 }
	return nil, .Out_Of_Memory
}

@(test)
checked_open_refuses_allocation_failure :: proc(t: ^testing.T) {
	p: Probes
	attempts := 0
	// lifetime: attempts belongs to this test and outlives open_checked.
	h, st, ok := open_checked(&p, 90_000, mem.Allocator{procedure = fail_session_allocation, data = &attempts})
	testing.expect(t, !ok && h == nil && st == nil)
	testing.expect_value(t, attempts, 1)
	testing.expect_value(t, p.launches + p.cancelled + p.revoked, 0)
}

@(private = "file")
target :: proc() -> http.Target {
	return http.Target{tls = true, authority = "api.openai.com", host = "api.openai.com", port = 443, kind = .Dns, origin = "/v1/responses"}
}

// What the pinned perform_at hands to a custom dial.
@(private = "file")
as_dialed :: proc(l: http.Limits) -> (http.Limits, http.Error) {
	r, err := http.normalize_limits(l)
	r.connect = min(r.connect, r.request)
	return r, err
}

@(private = "file")
S :: time.Second

// The same second as a plain i64, for absolute nanosecond arithmetic.
@(private = "file")
SN :: i64(time.Second)

@(test)
normalized_defaults_and_inherited_idle_are_safe :: proc(t: ^testing.T) {
	l, err := as_dialed({})
	testing.expect(t, err == .None && limits_safe(l))
	testing.expect_value(t, l.connect, 10 * S)
	testing.expect_value(t, l.idle, 60 * S)
	l, err = as_dialed({request = 30 * S})
	testing.expect(t, err == .None && limits_safe(l) && l.idle == 30 * S && l.connect == 10 * S)
	// A large connect is masked by a shorter request before the dial.
	l, err = as_dialed({connect = 30 * S, request = 5 * S})
	testing.expect(t, err == .None && limits_safe(l) && l.connect == 5 * S)
}

@(test)
negative_limits_never_reach_the_dialer :: proc(t: ^testing.T) {
	for l in ([?]http.Limits{{connect = -1}, {request = -1}, {idle = -1}}) {
		_, err := as_dialed(l)
		testing.expect_value(t, err, http.Error.Invalid_Input)
	}
}

// Through the pinned perform_with and the real custom dialer.
@(test)
perform_with_rejects_negative_limits_before_any_dial :: proc(t: ^testing.T) {
	for l in ([?]http.Limits{{connect = -1}, {request = -1}, {idle = -1}}) {
		p: Probes
		h, _ := open_with(t, &p, 120_000)
		if h == nil { return }
		req := http.new_request(.GET, "https://api.openai.com/v1/responses")
		req.limits = l
		_, fail := http.perform_with(req, dialer(h))
		testing.expect_value(t, fail.err, http.Error.Invalid_Input)
		testing.expect_value(t, fail.phase, http.Phase.Validate)
		r, _ := inspect(h)
		testing.expect_value(t, r.dials, 0)
		testing.expect_value(t, p.launches + p.cancelled + p.revoked, 0)
		release(&h)
	}
}

@(test)
perform_with_unsafe_normalized_limit_spends_one_dial_and_starts_nothing :: proc(t: ^testing.T) {
	p: Probes
	h, _ := open_with(t, &p, 120_000)
	if h == nil { return }
	defer release(&h)
	req := http.new_request(.GET, "https://api.openai.com/v1/responses")
	req.limits = {request = 60 * S + 1}
	_, fail := http.perform_with(req, dialer(h))
	testing.expect_value(t, fail.err, http.Error.Invalid_Input)
	testing.expect_value(t, fail.phase, http.Phase.Dial)
	r, _ := inspect(h)
	testing.expect(t, r.dials == 1 && r.connects == 0 && r.writes == 0 && !r.possible_write)
	testing.expect_value(t, p.launches + p.cancelled + p.revoked, 0)
}

@(test)
failed_preparation_leaves_a_terminal_session_with_a_fault :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 120_000)
	if h == nil { return }
	defer release(&h)
	tg := target()
	_, err, _ := dial_proc(st, &tg, {connect = 10 * S, request = 60 * S, idle = 60 * S})
	testing.expect_value(t, err, http.Error.Tls_Protocol)
	r, _ := inspect(h)
	testing.expect_value(t, r.stage, Stage.Terminal)
	testing.expect(t, r.fault != .None)
}

@(test)
caps_are_inclusive_and_one_nanosecond_more_is_unsafe :: proc(t: ^testing.T) {
	ok :: proc(l: http.Limits) -> bool {
		r, err := as_dialed(l)
		return err == .None && limits_safe(r)
	}
	testing.expect(t, ok({connect = 10 * S, request = 60 * S, idle = 60 * S}))
	testing.expect(t, !ok({connect = 10 * S + 1, request = 60 * S}))
	testing.expect(t, !ok({request = 60 * S + 1}))
	testing.expect(t, !ok({idle = 60 * S + 1}))
	testing.expect(t, !ok({request = time.Duration(max(i64))}))
	testing.expect(t, !ok({connect = time.Duration(max(i64)), request = time.Duration(max(i64))}))
	// Direct zero at the dial is not normalized again and is refused.
	testing.expect(t, !limits_safe({}))
	testing.expect(t, !limits_safe({connect = 1, request = 1}))
	testing.expect(t, !limits_safe({connect = 1, idle = 1}))
	testing.expect(t, !limits_safe({request = 1, idle = 1}))
	testing.expect(t, limits_safe({connect = 1, request = 1, idle = 1}))
}

@(test)
unsafe_limit_spends_one_dial_and_starts_nothing :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 120_000)
	if h == nil { return }
	defer release(&h)
	first := target()
	_, err, phase := dial_proc(st, &first, {connect = 10 * S + 1, request = 60 * S, idle = 60 * S})
	testing.expect_value(t, err, http.Error.Invalid_Input)
	testing.expect_value(t, phase, http.Phase.Dial)
	r, _ := inspect(h)
	testing.expect(t, r.dials == 1 && r.connects == 0 && r.writes == 0 && !r.possible_write && !r.pin_set)
	testing.expect_value(t, r.fault, Fault.Policy)
	testing.expect_value(t, p.cancelled + p.revoked + p.launches, 0)
	testing.expect_value(t, st.native.fd, i32(-1))
	// The dial is spent, so a second try is a policy denial.
	tg := target()
	_, err, _ = dial_proc(st, &tg, {connect = S, request = S, idle = S})
	testing.expect_value(t, err, http.Error.Policy_Denied)
}

@(test)
dial_without_a_reservation_never_launches_or_probes :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 120_000)
	if h == nil { return }
	defer release(&h)
	tg := target()
	// Nothing was reserved, so the dial fails closed at the claim and the
	// launcher is never called from inside the dial.
	_, err, phase := dial_proc(st, &tg, {connect = 10 * S, request = 60 * S, idle = 60 * S})
	testing.expect_value(t, err, http.Error.Tls_Protocol)
	testing.expect_value(t, phase, http.Phase.Dial)
	testing.expect_value(t, p.launches, 0)
	testing.expect_value(t, p.cancelled + p.revoked, 0)
	r, _ := inspect(h)
	testing.expect(t, r.dials == 1 && r.connects == 0 && r.writes == 0)
	testing.expect_value(t, st.native.fd, i32(-1))
}

@(test)
production_without_launcher_fails_closed :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 120_000)
	if h == nil { return }
	defer release(&h)
	st.native.launch = nil
	tg := target()
	_, err, _ := dial_proc(st, &tg, {connect = S, request = S, idle = S})
	testing.expect_value(t, err, http.Error.Tls_Protocol)
	testing.expect_value(t, p.cancelled + p.revoked, 0)
	r, _ := inspect(h)
	testing.expect(t, r.connects == 0 && r.writes == 0)
}

@(test)
dial_and_head_ends_follow_the_tighter_limit_and_turn :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 40_000) // turn of 40 s
	if h == nil { return }
	defer release(&h)
	s := st.start_ns
	e, ok := dial_end(st, {connect = 2 * S, request = 30 * S, idle = 30 * S})
	testing.expect(t, ok && e == s + 2 * SN)
	e, ok = dial_end(st, {connect = 10 * S, request = 3 * S, idle = 3 * S})
	testing.expect(t, ok && e == s + 3 * SN)
	e, ok = head_end(st, {connect = 10 * S, request = 30 * S, idle = 30 * S})
	testing.expect(t, ok && e == s + 30 * SN)
	e, ok = head_end(st, {connect = 10 * S, request = 60 * S, idle = 60 * S})
	testing.expect(t, ok && e == st.turn_end) // clipped, turn of 40 s
	_, ok = head_end(st, {connect = 10 * S, request = 60 * S + 1, idle = 60 * S})
	testing.expect(t, !ok)
	st.start_ns = max(i64) - SN // a sum that would wrap fails closed
	_, ok = head_end(st, {connect = 10 * S, request = 30 * S, idle = 30 * S})
	testing.expect(t, !ok)
}

@(test)
set_deadline_uses_the_supplied_end_clipped_to_the_turn :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 90_000)
	if h == nil { return }
	defer release(&h)
	s := st.start_ns
	head := s + 60 * SN
	conn_set_deadline(st, head)
	testing.expect_value(t, st.phase_end, head)
	conn_set_deadline(st, head) // repeated head waits keep the same end
	testing.expect_value(t, st.phase_end, head)
	// Payload progress renews idle beyond the old head end, inside the turn.
	conn_set_deadline(st, head + 20 * SN)
	testing.expect_value(t, st.phase_end, head + 20 * SN)
	// A shorter idle is honored.
	conn_set_deadline(st, s + 10 * SN)
	testing.expect_value(t, st.phase_end, s + 10 * SN)
	// Nothing outlives the turn, even when asked to.
	conn_set_deadline(st, st.turn_end + SN)
	testing.expect_value(t, st.phase_end, st.turn_end)
	conn_set_deadline(st, max(i64))
	testing.expect_value(t, st.phase_end, st.turn_end)
	conn_set_deadline(st, -5)
	testing.expect_value(t, st.phase_end, s)
	testing.expect_value(t, check(st), Op.Timeout) // already expired
}

// The session origin, not the machine clock epoch, is the lower bound.
@(test)
set_deadline_clamps_to_session_origin_and_turn_end :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 90_000)
	if h == nil { return }
	s := st.start_ns
	turn := st.turn_end
	testing.expect(t, s > 0)
	Row :: struct { deadline, want: i64 }
	rows := [?]Row{
		{min(i64), s},
		{-5, s},
		{0, s},
		{s - 1, s},
		{s, s},
		{s + 10 * SN, s + 10 * SN},
		{turn, turn},
		{turn + 1, turn},
		{max(i64), turn},
	}
	for row in rows {
		conn_set_deadline(st, row.deadline)
		testing.expect_value(t, st.phase_end, row.want)
	}
	release(&h)

	// Every end at or before the origin is expired for each way of looking.
	Probe :: enum { Check, Now, Fired }
	for deadline in ([?]i64{min(i64), -5, 0, 1}) {
		for probe in Probe {
			q: Probes
			sh, ss := open_secure(t, &q)
			if sh == nil { return }
			conn_set_deadline(ss, deadline)
			testing.expect_value(t, ss.phase_end, ss.start_ns)
			switch probe {
			case .Check: testing.expect_value(t, check(ss), Op.Timeout)
			case .Now:   testing.expect(t, conn_now(ss) >= ss.start_ns)
			case .Fired: testing.expect(t, conn_fired(ss))
			}
			expect_latched(t, sh, .Timeout, true)
			release(&sh)
		}
	}

	// A reading before the origin is a regression, judged before the phase end.
	for probe in Probe {
		q: Probes
		sh, ss := open_secure(t, &q)
		if sh == nil { return }
		ss.start_ns = tick_ns() + 30 * SN
		ss.prev_ns = ss.start_ns
		conn_set_deadline(ss, -5)
		testing.expect_value(t, ss.phase_end, ss.start_ns)
		switch probe {
		case .Check: testing.expect_value(t, check(ss), Op.Clock)
		case .Now:   testing.expect(t, conn_now(ss) < ss.start_ns)
		case .Fired: testing.expect(t, !conn_fired(ss))
		}
		expect_latched(t, sh, .Policy, false)
		r, _ := inspect(sh)
		testing.expect_value(t, r.facts.clock, Time_Fault.Regression)
		release(&sh)
	}
}

@(test)
equality_expires_and_latches_fired :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 90_000)
	if h == nil { return }
	defer release(&h)
	conn_set_deadline(st, tick_ns() + 30 * SN)
	testing.expect_value(t, check(st), Op.Ok) // just before
	testing.expect(t, !conn_fired(st))
	st.phase_end = st.prev_ns // equal to the last read, so now >= end
	testing.expect_value(t, check(st), Op.Timeout)
	testing.expect(t, conn_fired(st))
	r, _ := inspect(h)
	testing.expect_value(t, r.fault, Fault.Timeout)
}

@(test)
next_operation_timeout_only_shortens :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 90_000)
	if h == nil { return }
	defer release(&h)
	now := tick_ns()
	conn_set_deadline(st, now + 5 * SN)
	testing.expect(t, !conn_set_timeout(st, 0))
	testing.expect(t, !conn_set_timeout(st, -1))
	testing.expect(t, !conn_set_timeout(st, time.Duration(max(i64))))
	testing.expect(t, conn_set_timeout(st, 50 * S)) // longer than the phase
	testing.expect(t, effective_end(st) == st.phase_end)
	testing.expect(t, conn_set_timeout(st, S))
	testing.expect(t, effective_end(st) < st.phase_end)
}

@(test)
callback_delay_counts_and_slices_round_down :: proc(t: ^testing.T) {
	testing.expect_value(t, wait_slice(0, 1_900_000) / MS_TO_NS, i64(1))
	testing.expect_value(t, wait_slice(0, 999_999) / MS_TO_NS, i64(0))
	testing.expect_value(t, wait_slice(0, 500 * MS_TO_NS) / MS_TO_NS, i64(20))
	testing.expect_value(t, wait_slice(5, 5), i64(0))

	p := Probes{delay_ms = 15}
	h, st := open_with(t, &p, 90_000)
	if h == nil { return }
	defer release(&h)
	conn_set_deadline(st, tick_ns() + 5 * MS_TO_NS) // the callback outlasts the phase
	testing.expect_value(t, check(st), Op.Timeout)
	testing.expect(t, conn_fired(st))
}

// A live session as the exchange sees it after a successful dial.
@(private = "file")
open_secure :: proc(t: ^testing.T, p: ^Probes) -> (Handle, ^State) {
	h, st := open_with(t, p, 90_000)
	if st == nil { return nil, nil }
	st.sess.stage = .Secure
	return h, st
}

@(private = "file")
expect_latched :: proc(t: ^testing.T, h: Handle, fault: Fault, fired: bool, loc := #caller_location) {
	r, _ := inspect(h)
	testing.expect_value(t, r.stage, Stage.Terminal, loc = loc)
	testing.expect_value(t, r.fault, fault, loc = loc)
	testing.expect_value(t, r.facts.fired, fired, loc = loc)
}

@(test)
passing_now_returns_the_checked_reading :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_secure(t, &p)
	if h == nil { return }
	defer release(&h)
	now := conn_now(st)
	testing.expect_value(t, now, st.prev_ns)
	testing.expect(t, now < st.phase_end)
	testing.expect_value(t, p.cancelled, 1)
	testing.expect(t, !conn_fired(st))
	testing.expect_value(t, p.cancelled, 2)
	r, _ := inspect(h)
	testing.expect(t, r.stage == .Secure && r.fault == .None && !r.facts.reentry)
}

@(test)
now_and_fired_latch_phase_expiry :: proc(t: ^testing.T) {
	for use_now in ([?]bool{false, true}) {
		p: Probes
		h, st := open_secure(t, &p)
		if h == nil { return }
		conn_set_deadline(st, st.prev_ns)
		if use_now {
			testing.expect(t, conn_now(st) >= st.phase_end)
		} else {
			testing.expect(t, conn_fired(st))
		}
		expect_latched(t, h, .Timeout, true)
		release(&h)
	}
}

@(test)
now_and_fired_latch_turn_expiry :: proc(t: ^testing.T) {
	for use_now in ([?]bool{false, true}) {
		p: Probes
		h, st := open_secure(t, &p)
		if h == nil { return }
		st.turn_end = st.prev_ns
		if use_now {
			testing.expect(t, conn_now(st) >= st.turn_end)
		} else {
			testing.expect(t, conn_fired(st))
		}
		expect_latched(t, h, .Timeout, true)
		release(&h)
	}
}

// The next-operation end is tighter than both the phase and the turn here.
@(test)
now_and_fired_latch_operation_expiry :: proc(t: ^testing.T) {
	for use_now in ([?]bool{false, true}) {
		p: Probes
		h, st := open_secure(t, &p)
		if h == nil { return }
		testing.expect_value(t, check(st), Op.Ok)
		st.op_end = st.prev_ns
		if use_now {
			testing.expect(t, conn_now(st) >= st.op_end)
		} else {
			testing.expect(t, conn_fired(st))
		}
		expect_latched(t, h, .Timeout, true)
		release(&h)
	}
}

// A stored reading ahead of the clock is a regression. It is latched as a
// policy fault, and now must not hand out that unproven reading.
@(test)
now_and_fired_latch_a_clock_fault :: proc(t: ^testing.T) {
	for use_now in ([?]bool{false, true}) {
		p: Probes
		h, st := open_secure(t, &p)
		if h == nil { return }
		ahead := tick_ns() + 30 * SN
		st.prev_ns = ahead
		if use_now {
			testing.expect(t, conn_now(st) < ahead)
		} else {
			testing.expect(t, !conn_fired(st))
		}
		expect_latched(t, h, .Policy, false)
		r, _ := inspect(h)
		testing.expect_value(t, r.facts.clock, Time_Fault.Regression)
		release(&h)
	}
}

@(test)
now_and_fired_only_observe_before_secure :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_with(t, &p, 90_000)
	if h == nil { return }
	defer release(&h)
	before := st.sess.stage
	testing.expect(t, before != .Secure)
	st.phase_end = 0 // long passed
	_ = conn_now(st)
	testing.expect(t, !conn_fired(st))
	testing.expect_value(t, p.cancelled + p.revoked, 0)
	r, _ := inspect(h)
	testing.expect(t, r.stage == before && r.fault == .None && !r.facts.fired && !r.facts.reentry)
}

@(test)
now_and_fired_keep_the_stop_precedence :: proc(t: ^testing.T) {
	Row :: struct {
		cancel, turn, revoke: bool, // the phase end has always passed
		fault:                Fault,
		fired:                bool,
		revoked_calls:        int,
	}
	rows := [?]Row{
		{true, true, true, .Cancelled, false, 0},
		{false, true, true, .Timeout, true, 0},
		{false, false, true, .Revoked, false, 1},
		{false, false, false, .Timeout, true, 1},
	}
	for row in rows {
		for use_now in ([?]bool{false, true}) {
			p := Probes{cancel_from = 1 if row.cancel else 0, revoke_from = 1 if row.revoke else 0}
			h, st := open_secure(t, &p)
			if h == nil { return }
			st.phase_end = st.prev_ns
			if row.turn { st.turn_end = st.prev_ns }
			if use_now {
				_ = conn_now(st)
			} else {
				testing.expect_value(t, conn_fired(st), row.fired)
			}
			expect_latched(t, h, row.fault, row.fired)
			testing.expect_value(t, p.revoked, row.revoked_calls)
			// A latched session is only observed afterwards.
			calls := p.cancelled + p.revoked
			_ = conn_now(st)
			testing.expect_value(t, conn_fired(st), row.fired)
			testing.expect_value(t, p.cancelled + p.revoked, calls)
			release(&h)
		}
	}
}

@(test)
reentrant_now_and_fired_never_probe :: proc(t: ^testing.T) {
	for use_now in ([?]bool{false, true}) {
		p: Probes
		h, st := open_secure(t, &p)
		if h == nil { return }
		st.phase_end = st.prev_ns
		st.busy = true
		if use_now {
			_ = conn_now(st)
		} else {
			testing.expect(t, !conn_fired(st))
		}
		testing.expect(t, st.busy && st.facts.reentry && !st.facts.fired)
		testing.expect(t, st.sess.stage == .Secure && st.sess.fault == .None)
		testing.expect_value(t, p.cancelled + p.revoked, 0)
		st.busy = false
		release(&h)
	}
}

// An empty buffer performs no I/O and no check, and it must not strand the
// session as busy: close and release still work and nothing stays allocated.
@(test)
an_empty_buffer_leaves_the_session_usable :: proc(t: ^testing.T) {
	for write in ([?]bool{false, true}) {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		p: Probes
		// lifetime: p and track belong to this iteration and outlive release.
		h, st, ok := open_checked(&p, 90_000, mem.tracking_allocator(&track))
		if !testing.expect(t, ok) { return }
		defer release(&h) // a second release of a nil handle does nothing
		st.sess.stage = .Secure
		n, status := empty_call(st, write)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, status, http.Io_Status.Error)
		testing.expect(t, !st.busy && !st.facts.reentry)
		testing.expect_value(t, st.sess.fault, Fault.None)
		testing.expect_value(t, p.cancelled + p.revoked, 0)
		conn_close(st)
		testing.expect(t, st.closed)
		release(&h)
		testing.expect(t, h == nil)
		testing.expect_value(t, len(track.allocation_map), 0)
	}
}

@(test)
a_nested_empty_call_is_refused_and_keeps_the_owner_busy :: proc(t: ^testing.T) {
	for write in ([?]bool{false, true}) {
		p: Probes
		h, st := open_secure(t, &p)
		if h == nil { return }
		defer release(&h)
		p.nested, p.nested_write = st, write
		_ = conn_now(st) // the owner: it runs the callbacks while busy
		p.nested = nil
		testing.expect(t, p.nested_refused)
		testing.expect(t, p.nested_busy, "the nested call cleared the owner's busy flag")
		testing.expect(t, !st.busy && st.facts.reentry)
		testing.expect_value(t, st.sess.fault, Fault.Policy)
	}
}

@(test)
close_before_expiry_stays_secure_and_is_only_observed :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_secure(t, &p)
	if h == nil { return }
	defer release(&h)
	conn_close(st)
	st.phase_end = st.prev_ns // passes only after the close
	_ = conn_now(st)
	testing.expect(t, !conn_fired(st))
	testing.expect_value(t, p.cancelled + p.revoked, 0)
	r, _ := inspect(h)
	testing.expect(t, r.stage == .Secure && r.fault == .None && !r.facts.fired && !r.facts.reentry)
}

// A real context with no descriptor, so SSLRead runs and fails without any
// network. release tears it down.
@(private = "file")
open_reader :: proc(t: ^testing.T, p: ^Probes) -> (Handle, ^State) {
	rig, out := open_reader_rig(native_setup_ops(), p, context.allocator)
	testing.expectf(t, out.fail == .None && out.cleanup_ok, "reader setup %v", out)
	if out.fail != .None { return nil, nil }
	return rig.h, rig.st
}

@(private = "file")
read_nothing :: proc(t: ^testing.T, st: ^State, want := http.Io_Status.Error, loc := #caller_location) {
	buf: [64]u8
	n, status := conn_read(st, buf[:])
	testing.expect_value(t, n, 0, loc = loc)
	testing.expect_value(t, status, want, loc = loc)
}

// Control for the stop cases below: without a stop the native failure shows.
@(test)
failed_native_read_without_a_stop_is_an_io_fault :: proc(t: ^testing.T) {
	p: Probes
	h, st := open_reader(t, &p)
	if h == nil { return }
	defer release(&h)
	read_nothing(t, st)
	expect_latched(t, h, .Policy, false)
	testing.expect(t, st.facts.io_failed)
}

@(test)
stop_seen_after_native_read_wins_over_its_result :: proc(t: ^testing.T) {
	Row :: struct {
		probes:  Probes,
		expires: bool,
		fault:   Fault,
	}
	// Each stop starts at the second check, the one after SSLRead.
	rows := [?]Row{
		{{cancel_from = 2}, false, .Cancelled},
		{{revoke_from = 2}, false, .Revoked},
		{{delay_ms = 250, delay_from = 2}, true, .Timeout},
	}
	for row in rows {
		p := row.probes
		h, st := open_reader(t, &p)
		if h == nil { return }
		if row.expires { conn_set_deadline(st, tick_ns() + 200 * MS_TO_NS) }
		read_nothing(t, st, .Timeout if row.expires else .Error)
		testing.expect_value(t, p.cancelled, 2)
		expect_latched(t, h, row.fault, row.expires)
		testing.expect(t, !st.facts.io_failed)
		release(&h)
	}
}

@(test)
clock_check_equality_expires_at_exact_nanosecond :: proc(t: ^testing.T) {
	start, prev, end := i64(10), i64(20), i64(100)
	testing.expect_value(t, clock_check(start, prev, end - 1, end), Time_Fault.None)
	testing.expect_value(t, clock_check(start, prev, end, end), Time_Fault.Exhausted)
	testing.expect_value(t, wait_slice(end, end), i64(0))
	testing.expect_value(t, wait_slice(end - 1, end), i64(1))
}

// Controlled outcomes for the write loop. No context, network or certificate is
// involved. The descriptor is one end of a local pipe so waits are real.
@(private = "file")
Write_Step :: struct {
	rc:        i32,
	processed: uint,
}

@(private = "file")
Write_Script :: struct {
	steps:    [4]Write_Step,
	calls:    int,
	data:     [4]rawptr,
	lens:     [4]uint,
	drop_pin: bool, // the first call makes the session write guard deny
}

// Calls past the script repeat a pure would block.
@(private = "file")
p_write :: proc "c" (ctx: rawptr, data: rawptr, n: uint, processed: ^uint) -> i32 {
	st := (^State)(ctx)
	s := (^Write_Script)(st.native.launch_ctx)
	i := s.calls
	s.calls += 1
	if s.drop_pin { st.sess.pin_set = false }
	if i >= len(s.steps) {
		processed^ = 0
		return ERR_WOULD_BLOCK
	}
	s.data[i] = data
	s.lens[i] = n
	processed^ = s.steps[i].processed
	return s.steps[i].rc
}

// The write operation returns the errno captured immediately after a failed write.
@(private = "file")
Fill_Write :: proc(ctx: rawptr, fd: i32, data: rawptr, size: int) -> (int, i32)

@(private = "file")
native_fill_write :: proc(ctx: rawptr, fd: i32, data: rawptr, size: int) -> (int, i32) {
	n := posix.write(posix.FD(fd), ([^]u8)(data), uint(size))
	if n < 0 { return int(n), c_errno_loc()^ }
	return int(n), 0
}

@(private = "file")
fill_pipe :: proc(fd: i32, ctx: rawptr, write: Fill_Write) -> bool {
	fill: [4096]u8
	budget := 65536
	for size := len(fill); size > 0 && budget > 0; size /= 2 {
		for budget > 0 {
			budget -= 1
			n, err := write(ctx, fd, raw_data(fill[:]), size)
			if n > 0 { continue }
			if n == 0 { return false }
			if err == EINTR { continue }
			if err == EAGAIN {
				if size == 1 { return true }
				break
			}
			return false
		}
	}
	return false
}

@(private = "file")
Fill_Record :: struct { calls: int, mode: int, bad: bool, sizes: [14]int }

@(private = "file")
record_fill :: proc(ctx: rawptr, fd: i32, data: rawptr, size: int) -> (int, i32) {
	r := (^Fill_Record)(ctx)
	r.calls += 1
	if r.calls > 65536 { r.bad = true; return -1, 0 }
	if fd != 7 || data == nil || size < 1 || size > 4096 { r.bad = true; return -1, 0 }
	if r.calls <= len(r.sizes) { r.sizes[r.calls - 1] = size }
	switch r.mode {
	case 0: // One short write, then would-block at every size.
		if r.calls == 1 { return 1, 0 }
		return -1, EAGAIN
	case 1: return 0, 0
	case 2: return -1, 0
	case 3: return -1, EINTR
	case 4: return 1, 0
	}
	return -1, 0
}

@(test)
pipe_fill_requires_smallest_would_block_and_a_finite_budget :: proc(t: ^testing.T) {
	for mode in 0 ..= 4 {
		r := Fill_Record{mode = mode}
		// lifetime: this test owns r for the synchronous fill operation.
		ok := fill_pipe(7, &r, record_fill)
		want_calls := 14 if mode == 0 else 1
		if mode >= 3 { want_calls = 65536 }
		testing.expect(t, ok == (mode == 0) && r.calls == want_calls && !r.bad)
		if mode == 0 {
			want := [?]int{4096, 4096, 2048, 1024, 512, 256, 128, 64, 32, 16, 8, 4, 2, 1}
			for size, i in want { testing.expect_value(t, r.sizes[i], size) }
		}
	}
}

// The native steps of the reader and writer setup, so each one can be refused.
@(private = "file")
Setup_Ops :: struct {
	ctx:            rawptr,
	context_new:    proc(ctx: rawptr) -> rawptr,
	set_io:         proc(ctx, tls: rawptr) -> bool,
	set_connection: proc(ctx, tls: rawptr, st: ^State) -> bool,
	context_free:   proc(ctx, tls: rawptr),
	pipe:           proc(ctx: rawptr) -> (peer, writer: i32, ok: bool),
	get_flags:      proc(ctx: rawptr, fd: i32) -> i32,
	set_flags:      proc(ctx: rawptr, fd, flags: i32) -> bool,
	write:          Fill_Write,
	close:          proc(ctx: rawptr, fd: i32) -> bool,
}

// What one setup holds. The rig owns its handle, its context when owns_context
// is set, and both descriptors. -1 is no descriptor, zero is a real one.
@(private = "file")
Rig :: struct {
	h:            Handle,
	st:           ^State,
	writer, peer: i32,
	owns_context: bool,
}

@(private = "file")
Setup_Fail :: enum u8 { None, Open, Context, Io_Funcs, Connection, Pipe, Get_Flags, Set_Flags, Readback, Missing_Bit, Fill }

// The refused step and the rollback result are reported apart.
@(private = "file")
Setup_Outcome :: struct { fail: Setup_Fail, cleanup_ok: bool }

// The one release, for rollback and for the end of a test. The context and the
// descriptor are detached before the native release, and both closes are tried.
@(private = "file")
rig_close :: proc(ops: Setup_Ops, rig: ^Rig) -> bool {
	ok := true
	if rig.st != nil {
		tls := &rig.st.native.tls
		if rig.owns_context && tls.ctx != nil { ops.context_free(ops.ctx, tls.ctx) }
		tls.ctx = nil
		rig.st.native.launch_ctx = nil
		rig.st.native.fd = -1
		conn_close(rig.st)
		ok = !rig.st.facts.cleanup_failed
	}
	if rig.h != nil { release(&rig.h) }
	for fd in ([?]i32{rig.writer, rig.peer}) {
		if fd >= 0 && !ops.close(ops.ctx, fd) { ok = false }
	}
	rig^ = rig_empty()
	return ok
}

// An owner that holds nothing. Zero is a real descriptor, so the zero Rig is not it.
@(private = "file")
rig_empty :: proc() -> Rig {
	return {writer = -1, peer = -1}
}

// Rolls rig back once and hands out the empty owner. A setup returns this pair,
// never its own rig: a result list naming the rig beside the rollback that
// clears it could publish the pointers as they were before the release.
@(private = "file")
rig_refuse :: proc(ops: Setup_Ops, rig: ^Rig, fail: Setup_Fail) -> (Rig, Setup_Outcome) {
	cleanup_ok := rig_close(ops, rig)
	return rig_empty(), {fail, cleanup_ok}
}

@(private = "file")
rig_open :: proc(p: ^Probes, allocator: mem.Allocator) -> (rig: Rig, ok: bool) {
	rig = rig_empty()
	// lifetime: the caller owns p and keeps it alive until rig_close.
	rig.h, rig.st, ok = open_checked(p, 90_000, allocator)
	if ok { rig.st.sess.stage = .Secure }
	return
}

@(private = "file")
open_reader_rig :: proc(ops: Setup_Ops, p: ^Probes, allocator: mem.Allocator) -> (Rig, Setup_Outcome) {
	rig, opened := rig_open(p, allocator)
	if !opened { return rig_empty(), {.Open, true} }
	ctx := ops.context_new(ops.ctx)
	if ctx == nil { return rig_refuse(ops, &rig, .Context) }
	rig.st.native.tls.ctx = ctx
	rig.owns_context = true
	if !ops.set_io(ops.ctx, ctx) { return rig_refuse(ops, &rig, .Io_Funcs) }
	if !ops.set_connection(ops.ctx, ctx, rig.st) { return rig_refuse(ops, &rig, .Connection) }
	// The rig is read by the caller only after every step passed.
	return rig, {.None, true}
}

// A session that passes the write guard, with the write end of a nonblocking
// pipe as its descriptor. The script replaces the context and the launcher
// context, which the loop only hands through.
@(private = "file")
open_writer_rig :: proc(ops: Setup_Ops, p: ^Probes, s: ^Write_Script, full: bool, allocator: mem.Allocator) -> (Rig, Setup_Outcome) {
	rig, opened := rig_open(p, allocator)
	if !opened { return rig_empty(), {.Open, true} }
	peer, writer, piped := ops.pipe(ops.ctx)
	if !piped { return rig_refuse(ops, &rig, .Pipe) }
	rig.peer, rig.writer = peer, writer
	flags := ops.get_flags(ops.ctx, writer)
	if flags < 0 { return rig_refuse(ops, &rig, .Get_Flags) }
	if !ops.set_flags(ops.ctx, writer, flags | O_NONBLOCK) { return rig_refuse(ops, &rig, .Set_Flags) }
	confirmed := ops.get_flags(ops.ctx, writer)
	if confirmed < 0 { return rig_refuse(ops, &rig, .Readback) }
	if confirmed & O_NONBLOCK == 0 { return rig_refuse(ops, &rig, .Missing_Bit) }
	if full && !fill_pipe(writer, ops.ctx, ops.write) { return rig_refuse(ops, &rig, .Fill) }
	rig.st.sess.pin_set = true
	rig.st.sess.dials = 1
	rig.st.sess.connects = 1
	rig.st.native.fd = writer
	// lifetime: the caller owns s and keeps it alive until rig_close.
	rig.st.native.launch_ctx = s
	rig.st.native.tls.ctx = rig.st // not a context object, never freed
	return rig, {.None, true}
}

@(private = "file")
native_context_new :: proc(ctx: rawptr) -> rawptr {
	return SSLCreateContext(nil, SSL_CLIENT_SIDE, SSL_STREAM_TYPE)
}

@(private = "file")
native_set_io :: proc(ctx, tls: rawptr) -> bool {
	return SSLSetIOFuncs(tls, tls_io_read, tls_io_write) == 0
}

@(private = "file")
native_set_connection :: proc(ctx, tls: rawptr, st: ^State) -> bool {
	return SSLSetConnection(tls, st) == 0
}

@(private = "file")
native_context_free :: proc(ctx, tls: rawptr) { CFRelease(tls) }

@(private = "file")
native_pipe :: proc(ctx: rawptr) -> (peer, writer: i32, ok: bool) {
	fds := [2]posix.FD{-1, -1}
	if posix.pipe(&fds) != .OK { return -1, -1, false }
	return i32(fds[0]), i32(fds[1]), true
}

@(private = "file")
native_get_flags :: proc(ctx: rawptr, fd: i32) -> i32 { return c_fcntl(fd, F_GETFL, 0) }

@(private = "file")
native_set_flags :: proc(ctx: rawptr, fd, flags: i32) -> bool { return c_fcntl(fd, F_SETFL, flags) >= 0 }

@(private = "file")
native_close_pipe :: proc(ctx: rawptr, fd: i32) -> bool { return c_close(fd) == 0 }

@(private = "file")
native_setup_ops :: proc() -> Setup_Ops {
	return {
		context_new = native_context_new, set_io = native_set_io, set_connection = native_set_connection,
		context_free = native_context_free, pipe = native_pipe, get_flags = native_get_flags,
		set_flags = native_set_flags, write = native_fill_write, close = native_close_pipe,
	}
}

@(private = "file")
open_writer :: proc(t: ^testing.T, p: ^Probes, s: ^Write_Script, full: bool) -> (Handle, ^State, i32, bool) {
	rig, out := open_writer_rig(native_setup_ops(), p, s, full, context.allocator)
	testing.expectf(t, out.fail == .None && out.cleanup_ok, "writer setup %v", out)
	return rig.h, rig.st, rig.peer, out.fail == .None
}

@(private = "file")
close_writer :: proc(t: ^testing.T, h: ^Handle, st: ^State, peer: i32) {
	rig := Rig{h = h^, st = st, writer = st.native.fd, peer = peer}
	testing.expect(t, rig_close(native_setup_ops(), &rig))
	h^ = nil
}

// Refuses one chosen step and records every other one. No native object exists.
@(private = "file")
Setup_Record :: struct {
	fail:                              Setup_Fail,
	peer, writer:                      i32,
	bad_close:                         i32, // this descriptor reports a failed close, -1 none
	contexts, io_sets, connections:    int,
	context_frees, pipes, gets, sets:  int,
	flags_set:                         i32,
	closed:                            [2]i32,
	closes:                            int,
	token:                             u8, // stands for the context
	fill:                              Fill_Record,
}

// The descriptor flags before the setup touches them: read and write access.
@(private = "file")
ORIGINAL_FLAGS :: i32(2)

@(private = "file")
rec_context_new :: proc(ctx: rawptr) -> rawptr {
	r := (^Setup_Record)(ctx)
	r.contexts += 1
	return nil if r.fail == .Context else rawptr(&r.token)
}

@(private = "file")
rec_set_io :: proc(ctx, tls: rawptr) -> bool {
	r := (^Setup_Record)(ctx)
	r.io_sets += 1
	return r.fail != .Io_Funcs
}

@(private = "file")
rec_set_connection :: proc(ctx, tls: rawptr, st: ^State) -> bool {
	r := (^Setup_Record)(ctx)
	r.connections += 1
	return r.fail != .Connection
}

@(private = "file")
rec_context_free :: proc(ctx, tls: rawptr) {
	r := (^Setup_Record)(ctx)
	if tls == rawptr(&r.token) { r.context_frees += 1 }
}

@(private = "file")
rec_pipe :: proc(ctx: rawptr) -> (peer, writer: i32, ok: bool) {
	r := (^Setup_Record)(ctx)
	r.pipes += 1
	if r.fail == .Pipe { return -1, -1, false }
	return r.peer, r.writer, true
}

@(private = "file")
rec_get_flags :: proc(ctx: rawptr, fd: i32) -> i32 {
	r := (^Setup_Record)(ctx)
	r.gets += 1
	if r.gets == 1 { return -1 if r.fail == .Get_Flags else ORIGINAL_FLAGS }
	if r.fail == .Readback { return -1 }
	return ORIGINAL_FLAGS if r.fail == .Missing_Bit else r.flags_set
}

@(private = "file")
rec_set_flags :: proc(ctx: rawptr, fd, flags: i32) -> bool {
	r := (^Setup_Record)(ctx)
	r.sets += 1
	r.flags_set = flags
	return r.fail != .Set_Flags
}

@(private = "file")
rec_write :: proc(ctx: rawptr, fd: i32, data: rawptr, size: int) -> (int, i32) {
	r := (^Setup_Record)(ctx)
	return record_fill(&r.fill, fd, data, size)
}

@(private = "file")
rec_close :: proc(ctx: rawptr, fd: i32) -> bool {
	r := (^Setup_Record)(ctx)
	if r.closes < len(r.closed) { r.closed[r.closes] = fd }
	r.closes += 1
	return fd != r.bad_close
}

// lifetime: the caller owns r for every call through the returned operations.
@(private = "file")
recorded_setup_ops :: proc(r: ^Setup_Record) -> Setup_Ops {
	return {
		ctx = r, context_new = rec_context_new, set_io = rec_set_io, set_connection = rec_set_connection,
		context_free = rec_context_free, pipe = rec_pipe, get_flags = rec_get_flags,
		set_flags = rec_set_flags, write = rec_write, close = rec_close,
	}
}

@(test)
reader_setup_rolls_back_every_refused_step :: proc(t: ^testing.T) {
	Row :: struct {
		fail:                                  Setup_Fail,
		contexts, io_sets, connections, frees: int,
	}
	rows := [?]Row{
		{.Open, 0, 0, 0, 0},
		{.Context, 1, 0, 0, 0},
		{.Io_Funcs, 1, 1, 0, 1},
		{.Connection, 1, 1, 1, 1},
		{.None, 1, 1, 1, 1}, // freed by the closing release
	}
	for row in rows {
		p: Probes
		r := Setup_Record{fail = row.fail, bad_close = -1}
		attempts := 0
		// lifetime: attempts and r outlive the synchronous setup.
		allocator := mem.Allocator{procedure = fail_session_allocation, data = &attempts} if row.fail == .Open else context.allocator
		ops := recorded_setup_ops(&r)
		rig, out := open_reader_rig(ops, &p, allocator)
		testing.expect_value(t, out, Setup_Outcome{row.fail, true})
		if row.fail == .None {
			testing.expect(t, rig.h != nil && rig.st != nil && r.context_frees == 0)
			testing.expect(t, rig_close(ops, &rig))
		}
		// The whole owner is empty, after a refusal as after the closing release.
		testing.expectf(t, rig == rig_empty(), "%v left %v", row.fail, rig)
		testing.expectf(t, r.contexts == row.contexts && r.io_sets == row.io_sets && r.connections == row.connections &&
			r.context_frees == row.frees && r.pipes == 0 && r.closes == 0, "%v %v", row.fail, r)
	}
}

@(test)
writer_setup_rolls_back_every_refused_step :: proc(t: ^testing.T) {
	Row :: struct {
		fail:         Setup_Fail,
		mode:         int, // of record_fill
		full:         bool,
		peer, writer: i32,
		gets, writes: int,
	}
	rows := [?]Row{
		{.Open, 0, false, 5, 7, 0, 0},
		{.Pipe, 0, false, 5, 7, 0, 0},
		{.Get_Flags, 0, false, 5, 7, 1, 0},
		{.Set_Flags, 0, true, 5, 7, 1, 0},
		{.Readback, 0, true, 5, 7, 2, 0},
		{.Missing_Bit, 0, true, 5, 7, 2, 0},
		{.Get_Flags, 0, false, 0, 7, 1, 0}, // descriptor zero is closed too
		{.Fill, 1, true, 5, 7, 2, 1},
		{.Fill, 2, true, 5, 7, 2, 1},
		{.Fill, 3, true, 5, 7, 2, 65536},
		{.Fill, 4, true, 0, 7, 2, 65536},
		{.None, 0, false, 5, 7, 2, 0}, // an unfilled pipe is never written
		{.None, 0, true, 5, 7, 2, 14},
		{.None, 0, false, 5, 0, 2, 0},
	}
	for row in rows {
		// Bit zero and one choose which close reports a failure.
		for bad in 0 ..< 3 {
			p: Probes
			s: Write_Script
			r := Setup_Record{fail = row.fail, peer = row.peer, writer = row.writer, fill = {mode = row.mode}}
			r.bad_close = -1 if bad == 0 else (row.writer if bad == 1 else row.peer)
			attempts := 0
			// lifetime: attempts, r, p and s outlive the synchronous setup.
			allocator := mem.Allocator{procedure = fail_session_allocation, data = &attempts} if row.fail == .Open else context.allocator
			ops := recorded_setup_ops(&r)
			rig, out := open_writer_rig(ops, &p, &s, row.full, allocator)
			testing.expectf(t, out.fail == row.fail, "%v %v got %v", row, bad, out)
			opened := row.fail != .Open && row.fail != .Pipe
			closed_ok := bad == 0 || !opened
			if row.fail == .None {
				testing.expect(t, rig.st != nil && rig.st.native.fd == row.writer && r.closes == 0)
				testing.expect_value(t, r.flags_set, ORIGINAL_FLAGS | O_NONBLOCK)
				testing.expect_value(t, rig_close(ops, &rig), closed_ok)
			} else {
				testing.expect_value(t, out.cleanup_ok, closed_ok)
			}
			testing.expectf(t, rig == rig_empty(), "%v %v left %v", row, bad, rig)
			if r.sets > 0 { testing.expect_value(t, r.flags_set, ORIGINAL_FLAGS | O_NONBLOCK) }
			testing.expectf(t, r.gets == row.gets && r.fill.calls == row.writes && !r.fill.bad, "%v %v", row, r.gets)
			testing.expect_value(t, r.closes, 2 if opened else 0)
			if opened { testing.expect(t, r.closed == [2]i32{row.writer, row.peer}) }
			testing.expect_value(t, r.contexts, 0) // no TLS object on this path
			testing.expect_value(t, s.calls, 0)
		}
	}
}

@(private = "file")
write_buf: [TLS_WRITE_CHUNK + 512]u8

@(test)
tls_write_hands_over_at_most_one_record :: proc(t: ^testing.T) {
	p: Probes
	s := Write_Script{steps = {0 = {0, TLS_WRITE_CHUNK}}}
	h, st, peer, ok := open_writer(t, &p, &s, false)
	testing.expect(t, ok)
	if !ok { return }
	defer close_writer(t, &h, st, peer)
	n, op := tls_write_loop(st, write_buf[:], p_write)
	testing.expect_value(t, n, TLS_WRITE_CHUNK)
	testing.expect_value(t, op, Op.Ok)
	testing.expect_value(t, s.calls, 1)
	testing.expect_value(t, s.lens[0], uint(TLS_WRITE_CHUNK))
	testing.expect(t, s.data[0] == rawptr(&write_buf[0]))
	testing.expect(t, st.sess.writes == 1 && st.sess.possible_write)
	testing.expect(t, st.sess.stage == .Secure && st.sess.fault == .None)
}

@(test)
tls_write_flushes_accepted_bytes_without_resending_them :: proc(t: ^testing.T) {
	for accepted in ([?]uint{TLS_WRITE_CHUNK, 100}) {
		p: Probes
		s := Write_Script{steps = {0 = {ERR_WOULD_BLOCK, accepted}, 1 = {ERR_WOULD_BLOCK, 0}, 2 = {0, 0}}}
		h, st, peer, ok := open_writer(t, &p, &s, false)
		testing.expect(t, ok)
		if !ok { return }
		n, op := tls_write_loop(st, write_buf[:], p_write)
		testing.expect_value(t, n, int(accepted))
		testing.expect_value(t, op, Op.Ok)
		testing.expect_value(t, s.calls, 3)
		testing.expect(t, s.data[0] == rawptr(&write_buf[0]))
		for i in 1 ..< 3 {
			testing.expect(t, s.data[i] == nil)
			testing.expect_value(t, s.lens[i], uint(0))
		}
		testing.expect_value(t, st.sess.writes, u32(3))
		// Three attempts and two waits, each wait checking before and after.
		testing.expect_value(t, p.cancelled, 7)
		testing.expect_value(t, p.revoked, 7)
		close_writer(t, &h, st, peer)
	}
}

@(test)
tls_write_retries_the_same_bytes_when_none_were_accepted :: proc(t: ^testing.T) {
	p: Probes
	s := Write_Script{steps = {0 = {ERR_WOULD_BLOCK, 0}, 1 = {0, TLS_WRITE_CHUNK}}}
	h, st, peer, ok := open_writer(t, &p, &s, false)
	testing.expect(t, ok)
	if !ok { return }
	defer close_writer(t, &h, st, peer)
	n, op := tls_write_loop(st, write_buf[:], p_write)
	testing.expect_value(t, n, TLS_WRITE_CHUNK)
	testing.expect_value(t, op, Op.Ok)
	testing.expect_value(t, s.calls, 2)
	testing.expect(t, s.data[1] == s.data[0] && s.data[1] == rawptr(&write_buf[0]))
	testing.expect_value(t, s.lens[1], uint(TLS_WRITE_CHUNK))
	testing.expect_value(t, st.sess.writes, u32(2))
}

// A write that drains at once needs no flush. A short buffer is offered whole and
// a partial acceptance is reported as is, so the caller sends only the rest.
@(test)
tls_write_reports_first_call_progress_without_a_flush :: proc(t: ^testing.T) {
	Row :: struct {
		offered, accepted: uint,
	}
	rows := [?]Row{{22, 22}, {TLS_WRITE_CHUNK, 100}}
	for row in rows {
		p: Probes
		s := Write_Script{steps = {0 = {0, row.accepted}}}
		h, st, peer, ok := open_writer(t, &p, &s, false)
		testing.expect(t, ok)
		if !ok { return }
		n, op := tls_write_loop(st, write_buf[:row.offered], p_write)
		testing.expect_value(t, n, int(row.accepted))
		testing.expect_value(t, op, Op.Ok)
		testing.expect_value(t, s.calls, 1)
		testing.expect_value(t, s.lens[0], row.offered)
		testing.expect(t, s.data[0] == rawptr(&write_buf[0]))
		testing.expect_value(t, st.sess.writes, u32(1))
		testing.expect(t, st.sess.stage == .Secure && st.sess.fault == .None)
		close_writer(t, &h, st, peer)
	}
}

// The script accepts bytes and then stays blocked, so each stop arrives while
// they are still unflushed.
@(test)
tls_write_stop_during_flush_wins_and_is_terminal :: proc(t: ^testing.T) {
	Expiry :: enum { None, Phase, Operation, Turn }
	Row :: struct {
		probes: Probes,
		full:   bool, // the wait itself stays blocked
		expiry: Expiry,
		op:     Op,
		fault:  Fault,
		calls:  int, // zero when it depends on timing
	}
	rows := [?]Row{
		// The fourth check opens the first flush attempt.
		{{cancel_from = 4}, false, .None, .Cancelled, .Cancelled, 1},
		{{revoke_from = 4}, false, .None, .Revoked, .Revoked, 1},
		// The fourth check is inside a wait on a full pipe.
		{{cancel_from = 4}, true, .None, .Cancelled, .Cancelled, 1},
		{{revoke_from = 4}, true, .None, .Revoked, .Revoked, 1},
		{{}, true, .Phase, .Timeout, .Timeout, 1},
		{{}, true, .Operation, .Timeout, .Timeout, 1},
		{{}, true, .Turn, .Timeout, .Timeout, 1},
		{{}, false, .Phase, .Timeout, .Timeout, 0},
	}
	for row in rows {
		p := row.probes
		s := Write_Script{steps = {0 = {ERR_WOULD_BLOCK, 100}, 1 = {ERR_WOULD_BLOCK, 0}, 2 = {ERR_WOULD_BLOCK, 0}, 3 = {ERR_WOULD_BLOCK, 0}}}
		h, st, peer, ok := open_writer(t, &p, &s, row.full)
		testing.expect(t, ok)
		if !ok { return }
		end := tick_ns() + 100 * MS_TO_NS
		switch row.expiry {
		case .None:
		case .Phase:     st.phase_end = end
		case .Operation: st.op_end = end
		case .Turn:      st.turn_end = end
		}
		n, op := tls_write_loop(st, write_buf[:], p_write)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, op, row.op)
		if row.calls > 0 {
			testing.expect_value(t, s.calls, row.calls)
			testing.expect_value(t, st.sess.writes, u32(row.calls))
		}
		testing.expect(t, st.sess.writes >= 1 && st.sess.possible_write)
		expect_latched(t, h, row.fault, row.fault == .Timeout)
		testing.expect(t, !st.facts.io_failed)
		calls := s.calls
		wn, ws := conn_write(st, write_buf[:])
		testing.expect(t, wn == 0 && ws == .Error)
		rn, rs := conn_read(st, write_buf[:])
		testing.expect(t, rn == 0 && rs == .Error)
		testing.expect_value(t, s.calls, calls)
		close_writer(t, &h, st, peer)
	}
}

@(test)
tls_write_guard_runs_before_every_flush :: proc(t: ^testing.T) {
	p: Probes
	s := Write_Script{steps = {0 = {ERR_WOULD_BLOCK, 100}, 1 = {0, 0}}, drop_pin = true}
	h, st, peer, ok := open_writer(t, &p, &s, false)
	testing.expect(t, ok)
	if !ok { return }
	defer close_writer(t, &h, st, peer)
	n, op := tls_write_loop(st, write_buf[:], p_write)
	testing.expect_value(t, n, 0)
	testing.expect_value(t, op, Op.Failed)
	testing.expect_value(t, s.calls, 1)
	testing.expect_value(t, st.sess.writes, u32(1))
	expect_latched(t, h, .Policy, false)
}

@(test)
tls_write_contract_violations_fail_closed :: proc(t: ^testing.T) {
	Row :: struct {
		first, second: Write_Step,
		calls:         int,
	}
	rows := [?]Row{
		{{ERR_CLOSED_ABORT, 0}, {}, 1},
		{{ERR_CLOSED_ABORT, 100}, {}, 1},
		{{0, 0}, {}, 1},
		{{0, TLS_WRITE_CHUNK + 1}, {}, 1},
		{{ERR_WOULD_BLOCK, 100}, {0, 1}, 2},
		{{ERR_WOULD_BLOCK, 100}, {ERR_CLOSED_ABORT, 0}, 2},
	}
	for row in rows {
		p: Probes
		s := Write_Script{steps = {0 = row.first, 1 = row.second}}
		h, st, peer, ok := open_writer(t, &p, &s, false)
		testing.expect(t, ok)
		if !ok { return }
		n, op := tls_write_loop(st, write_buf[:], p_write)
		testing.expect_value(t, n, 0)
		testing.expect_value(t, op, Op.Failed)
		testing.expect_value(t, s.calls, row.calls)
		close_writer(t, &h, st, peer)
	}

	p: Probes
	s: Write_Script
	h, st, peer, ok := open_writer(t, &p, &s, false)
	testing.expect(t, ok)
	if !ok { return }
	defer close_writer(t, &h, st, peer)
	_, op := tls_write_loop(st, write_buf[:0], p_write)
	testing.expect_value(t, op, Op.Failed)
	_, op = tls_write_loop(st, write_buf[:], nil)
	testing.expect_value(t, op, Op.Failed)
	testing.expect(t, s.calls == 0 && st.sess.writes == 0)
}

// A stop raised by the second check is reported instead of the I/O error.
@(test)
tls_write_stop_wins_over_a_fatal_result :: proc(t: ^testing.T) {
	p := Probes{cancel_from = 2}
	s := Write_Script{steps = {0 = {ERR_CLOSED_ABORT, 0}}}
	h, st, peer, ok := open_writer(t, &p, &s, false)
	testing.expect(t, ok)
	if !ok { return }
	defer close_writer(t, &h, st, peer)
	n, op := tls_write_loop(st, write_buf[:], p_write)
	testing.expect_value(t, n, 0)
	testing.expect_value(t, op, Op.Cancelled)
	expect_latched(t, h, .Cancelled, false)
}
