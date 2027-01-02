#+test
package servingadmission

import "core:testing"

SEC :: NS_PER_SECOND

@(private = "file")
cold :: proc(t: ^testing.T, g: u64) -> State {
	s, ok := init(g)
	testing.expect(t, ok)
	return s
}

@(private = "file")
ctl :: proc(kind: Control_Kind, g, r: u64) -> Control {
	return Control{kind = kind, generation = g, request = r}
}

@(test)
cold_state_is_open_with_no_lease_and_no_slot :: proc(t: ^testing.T) {
	_, zero_ok := init(0)
	testing.expect(t, !zero_ok)
	s := cold(t, 7)
	testing.expect(t, invariant(&s))
	testing.expect(t, !s.retired && !s.lease_live && s.queued == 0 && s.running == 0)
	testing.expect(t, queue(&s, 7, 1, 0))
	testing.expect(t, start(&s, 7, 1, 0))
}

@(test)
close_confirm_open_follow_the_lease_rules :: proc(t: ^testing.T) {
	s := cold(t, 3)
	e := control(&s, ctl(.Close, 3, 10), 100)
	testing.expect_value(t, e, Control_Effect{outcome = .Ack, state = .Closed, request = 10})
	testing.expect_value(t, s.lease_deadline, u64(100) + 120 * SEC)
	// A second owner replaces the first. The first owner is then expired.
	e = control(&s, ctl(.Close, 3, 11), 200)
	testing.expect_value(t, e.state, Ack_State.Closed)
	testing.expect_value(t, s.lease_owner, u64(11))
	e = control(&s, ctl(.Confirm, 3, 10), 201)
	testing.expect_value(t, e.state, Ack_State.Expired)
	testing.expect(t, s.lease_live && s.lease_owner == 11) // never clears another live lease
	e = control(&s, ctl(.Confirm, 3, 11), 202)
	testing.expect_value(t, e.state, Ack_State.Closed)
	e = control(&s, ctl(.Open, 3, 99), 203) // OPEN clears the lease whatever its owner
	testing.expect_value(t, e.state, Ack_State.Open)
	testing.expect(t, !s.lease_live)
	e = control(&s, ctl(.Confirm, 3, 11), 204)
	testing.expect_value(t, e.state, Ack_State.Expired)
	testing.expect(t, invariant(&s))
}

@(test)
lease_seconds_are_clamped_and_expire_exactly_at_the_deadline :: proc(t: ^testing.T) {
	s := cold(t, 1)
	c := Control{kind = .Close, generation = 1, request = 5, seconds = -9, has_seconds = true}
	_ = control(&s, c, 1000)
	testing.expect_value(t, s.lease_deadline, u64(1000) + 1 * SEC)
	c.seconds = 100000
	_ = control(&s, c, 1000)
	testing.expect_value(t, s.lease_deadline, u64(1000) + 600 * SEC)
	c.seconds = 1
	_ = control(&s, c, 1000)
	deadline := s.lease_deadline
	// One tick before the deadline the lease is live and refuses a start.
	testing.expect(t, queue(&s, 1, 1, deadline - 1))
	testing.expect(t, !start(&s, 1, 1, deadline - 1))
	testing.expect(t, s.lease_live && s.queued == 1)
	// At the deadline it has expired and the start is allowed.
	testing.expect(t, start(&s, 1, 1, deadline))
	testing.expect(t, !s.lease_live && s.running == 1 && s.queued == 0)
	// A saturated deadline never wraps.
	s2 := cold(t, 1)
	_ = control(&s2, ctl(.Close, 1, 1), max(u64) - 5)
	testing.expect_value(t, s2.lease_deadline, max(u64))
	testing.expect_value(t, sat_add(max(u64), 1), max(u64))
}

@(test)
confirm_after_expiry_is_expired_and_reopens :: proc(t: ^testing.T) {
	s := cold(t, 1)
	c := Control{kind = .Close, generation = 1, request = 5, seconds = 1, has_seconds = true}
	_ = control(&s, c, 0)
	e := control(&s, ctl(.Confirm, 1, 5), SEC - 1)
	testing.expect_value(t, e.state, Ack_State.Closed)
	e = control(&s, ctl(.Confirm, 1, 5), SEC)
	testing.expect_value(t, e.state, Ack_State.Expired)
	testing.expect(t, !s.lease_live)
}

@(test)
foreign_generation_is_stale_and_changes_nothing :: proc(t: ^testing.T) {
	s := cold(t, 4)
	_ = control(&s, ctl(.Close, 4, 1), 0)
	before := s
	for kind in Control_Kind {
		e := control(&s, ctl(kind, 5, 1), 10 * SEC * 1000)
		testing.expect_value(t, e.outcome, Outcome.Stale)
		testing.expect_value(t, s, before)
	}
	testing.expect(t, !queue(&s, 5, 1, 0) && !start(&s, 5, 1, 0) && !read(&s, 5, 1) && !finish(&s, 5, 1))
	testing.expect_value(t, s, before)
}

@(test)
slot_lifecycle_counts_one_and_releases_only_its_own_ticket :: proc(t: ^testing.T) {
	s := cold(t, 2)
	testing.expect(t, !queue(&s, 2, 0, 0)) // ticket zero is never valid
	testing.expect(t, queue(&s, 2, 5, 0))
	testing.expect(t, !queue(&s, 2, 6, 0)) // one slot only
	e := control(&s, ctl(.Close, 2, 1), 1) // lease permits the queue but blocks the start
	testing.expect_value(t, e.queued, u8(1))
	testing.expect_value(t, e.running, u8(0))
	testing.expect(t, !start(&s, 2, 5, 2))
	testing.expect(t, !finish(&s, 2, 6) && s.queued == 1) // wrong ticket
	_ = control(&s, ctl(.Open, 2, 1), 3)
	testing.expect(t, !start(&s, 2, 6, 3)) // wrong ticket
	testing.expect(t, start(&s, 2, 5, 3))
	testing.expect(t, !start(&s, 2, 5, 3)) // consumed once only
	e = control(&s, ctl(.Close, 2, 9), 4) // running work may finish under a lease
	testing.expect_value(t, e.running, u8(1))
	testing.expect_value(t, e.queued, u8(0))
	testing.expect(t, read(&s, 2, 5))
	testing.expect(t, !read(&s, 2, 5)) // at most one read
	testing.expect(t, !read(&s, 2, 6))
	testing.expect(t, !finish(&s, 1, 5)) // wrong generation
	testing.expect(t, finish(&s, 2, 5))
	testing.expect(t, !finish(&s, 2, 5)) // no double release
	testing.expect(t, invariant(&s))
	// A late finish of an old ticket cannot drop a later slot.
	testing.expect(t, queue(&s, 2, 8, 5))
	testing.expect(t, !finish(&s, 2, 5))
	testing.expect(t, s.queued == 1 && s.ticket == 8)
}

@(test)
retirement_is_absorbing_and_drains_a_running_slot :: proc(t: ^testing.T) {
	s := cold(t, 9)
	testing.expect(t, queue(&s, 9, 1, 0))
	testing.expect(t, start(&s, 9, 1, 0))
	e := control(&s, ctl(.Retire, 9, 0), 5)
	testing.expect_value(t, e.outcome, Outcome.Retired)
	testing.expect(t, s.retired && s.running == 1 && invariant(&s))
	for kind in Control_Kind {
		testing.expect_value(t, control(&s, ctl(kind, 9, 1), 6).outcome, Outcome.Ignored)
	}
	testing.expect(t, !read(&s, 9, 1)) // no new read grant after retirement
	testing.expect(t, !queue(&s, 9, 2, 6))
	testing.expect(t, finish(&s, 9, 1))
	testing.expect(t, s.retired && s.running == 0 && invariant(&s))
	testing.expect(t, !queue(&s, 9, 3, 7) && !start(&s, 9, 3, 7))
	// Retiring a queued slot discards its grant.
	q := cold(t, 9)
	testing.expect(t, queue(&q, 9, 4, 0))
	_ = control(&q, ctl(.Retire, 9, 0), 1)
	testing.expect(t, q.queued == 0 && !start(&q, 9, 4, 2) && invariant(&q))
	// A lease dies with the generation and expiry never revives it.
	l := cold(t, 9)
	_ = control(&l, ctl(.Close, 9, 1), 0)
	_ = control(&l, ctl(.Retire, 9, 0), 1)
	expire(&l, 1000 * SEC)
	testing.expect(t, l.retired && !l.lease_live && invariant(&l))
}

@(test)
parse_accepts_only_canonical_control_lines :: proc(t: ^testing.T) {
	c, ok := parse_control("CLOSE 3 10")
	testing.expect(t, ok && c == Control{kind = .Close, generation = 3, request = 10})
	c, ok = parse_control("CLOSE 3 10 -5")
	testing.expect(t, ok && c.has_seconds && c.seconds == -5)
	c, ok = parse_control("CLOSE 3 10 0")
	testing.expect(t, ok && c.has_seconds && c.seconds == 0)
	c, ok = parse_control("CONFIRM 18446744073709551615 1")
	testing.expect(t, ok && c.generation == max(u64) && c.kind == .Confirm)
	c, ok = parse_control("OPEN 1 2")
	testing.expect(t, ok && c.kind == .Open)
	c, ok = parse_control("RETIRE 1")
	testing.expect(t, ok && c.kind == .Retire && c.request == 0)
	c, ok = parse_control("CLOSE 1 2 -9223372036854775808")
	testing.expect(t, ok && c.seconds == min(i64))
	c, ok = parse_control("CLOSE 1 2 9223372036854775807")
	testing.expect(t, ok && c.seconds == max(i64))
	bad := [?]string {
		"", " ", "CLOSE", "CLOSE 1", "CLOSE 0 1", "CLOSE 1 0", "CLOSE 01 1", "CLOSE 1 01", "CLOSE +1 1",
		"CLOSE 1 1 01", "CLOSE 1 1 -0", "CLOSE 1 1 +5", "CLOSE 1 1 1 1", "CLOSE  1 1", "CLOSE 1 1 ", " CLOSE 1 1",
		"close 1 1", "CONFIRM 1", "CONFIRM 1 1 5", "OPEN 1", "OPEN 1 2 3", "RETIRE", "RETIRE 1 2", "RETIRE 0",
		"RETIRE x", "CLOSE 18446744073709551616 1", "CLOSE 1 1 9223372036854775808",
		"CLOSE 1 1 -9223372036854775809", "CLOSE 1 1 5x", "STOP 1", "CLOSE 1\t1", "ACK 1 1 OPEN 0 0",
	}
	for line in bad {
		_, line_ok := parse_control(line)
		testing.expectf(t, !line_ok, "accepted %q", line)
	}
	long: [MAX_LINE]u8
	for i in 0 ..< len(long) { long[i] = 'A' }
	_, long_ok := parse_control(string(long[:]))
	testing.expect(t, !long_ok)
}

@(test)
output_lines_are_exact_and_bounded :: proc(t: ^testing.T) {
	buf: [MAX_LINE]u8
	e := Control_Effect{outcome = .Ack, state = .Expired, request = 12, running = 1, queued = 0}
	n := format_ack(buf[:], 34, e)
	testing.expect_value(t, string(buf[:n]), "ACK 34 12 EXPIRED 1 0\n")
	e.state = .Open
	n = format_ack(buf[:], max(u64), e)
	testing.expect_value(t, string(buf[:n]), "ACK 18446744073709551615 12 OPEN 1 0\n")
	e.state = .Closed
	n = format_ack(buf[:], 1, e)
	testing.expect_value(t, string(buf[:n]), "ACK 1 12 CLOSED 1 0\n")
	testing.expect_value(t, format_ack(buf[:], 1, Control_Effect{outcome = .Stale}), 0)
	testing.expect_value(t, format_ack(buf[:5], 1, e), 0) // too small
	n = format_queued(buf[:], 8, 3)
	testing.expect_value(t, string(buf[:n]), "QUEUED 8 3\n")
	testing.expect_value(t, format_queued(buf[:4], 8, 3), 0)
	n = format_ready(buf[:], 2, 65535)
	testing.expect_value(t, string(buf[:n]), "READY 2 65535\n")
	testing.expect_value(t, format_ready(buf[:], 2, 0), 0)
	testing.expect_value(t, format_ready(buf[:], 2, 65536), 0)
	worst := Control_Effect{outcome = .Ack, state = .Expired, request = max(u64), running = 1, queued = 1}
	testing.expect(t, format_ack(buf[:], max(u64), worst) > 0 && format_ack(buf[:], max(u64), worst) < MAX_LINE)
}

// Every state reachable from cold within a small alphabet keeps the
// invariant, queued plus running never exceeds one, retirement never reverts,
// and a retired generation never grants anything new.
@(test)
exhaustive_reachability_keeps_the_invariants :: proc(t: ^testing.T) {
	Step :: struct {
		op: u8,
		g, k: u64,
		now:  u64,
	}
	steps: [dynamic]Step
	defer delete(steps)
	for now in ([]u64{0, SEC, 2 * SEC}) {
		for g in ([]u64{1, 2}) {
			for k in ([]u64{1, 2}) {
				for op in 0 ..< u8(8) { append(&steps, Step{op, g, k, now}) }
			}
		}
	}
	apply :: proc(s: ^State, st: Step) -> (grant: bool) {
		switch st.op {
		case 0: _ = control(s, Control{kind = .Close, generation = st.g, request = st.k, seconds = 1, has_seconds = true}, st.now)
		case 1: _ = control(s, Control{kind = .Confirm, generation = st.g, request = st.k}, st.now)
		case 2: _ = control(s, Control{kind = .Open, generation = st.g, request = st.k}, st.now)
		case 3: _ = control(s, Control{kind = .Retire, generation = st.g}, st.now)
		case 4: return queue(s, st.g, st.k, st.now)
		case 5: return start(s, st.g, st.k, st.now)
		case 6: return read(s, st.g, st.k)
		case 7: return finish(s, st.g, st.k)
		}
		return false
	}
	// Breadth first over distinct states, the depth is bounded by the frontier.
	seen: [dynamic]State
	defer delete(seen)
	frontier: [dynamic]State
	defer delete(frontier)
	first := cold(t, 1)
	append(&seen, first)
	append(&frontier, first)
	for depth in 0 ..< 6 {
		next: [dynamic]State
		defer delete(next)
		for from in frontier {
			for st in steps {
				s := from
				was_retired := s.retired
				granted_before := s.read_granted
				grant := apply(&s, st)
				testing.expectf(t, invariant(&s), "invariant broken at depth %d", depth)
				testing.expect(t, !was_retired || s.retired)
				if was_retired { testing.expect(t, !grant || st.op == 7) }
				if st.op == 6 && grant { testing.expect(t, !granted_before && s.read_granted) }
				known := false
				for old in seen { if old == s { known = true; break } }
				if !known {
					append(&seen, s)
					append(&next, s)
				}
			}
		}
		clear(&frontier)
		for s in next { append(&frontier, s) }
		if len(frontier) == 0 { break }
	}
	testing.expect(t, len(seen) > 20)
}
