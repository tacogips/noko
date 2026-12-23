package consumer

// Public behaviour of the control decisions and the decoded control keys.

import "core:testing"
import tc "../../../odin/tuicontrol"
import input "../../../odin/terminalinput"

HEAD := tc.Head{revision = 5}
TARGET := tc.Target{run_id = 7}

// A live view at revision 5 after the first read.
connected :: proc(s: ^tc.State) {
	tc.start(s, 0)
	e := tc.step(s, {kind = .Tick, now = 100})
	tc.step(s, {kind = .Reply, now = 100, generation = e.generation, request = e.request, status = .Ok, target = TARGET, head = HEAD})
}

prompt :: proc(s: ^tc.State) {
	tc.step(s, {kind = .Arm, now = 100})
	tc.step(s, {kind = .Drawn, now = 100})
}

@(test)
recovery_cycle_is_bounded :: proc(t: ^testing.T) {
	s: tc.State
	tc.start(&s, 0)
	waits: [3]u64
	starts, now := 0, u64(0)
	since := u64(0)
	for now < 20_000 {
		e := tc.step(&s, {kind = .Tick, now = now})
		#partial switch e.kind {
		case .Start:
			if starts < len(waits) {waits[starts] = now - since}
			starts += 1
		case .Retire:
			since = now
		}
		now += 1
	}
	testing.expect_value(t, starts, 3)
	testing.expect_value(t, waits, [3]u64{100, 200, 400})
	testing.expect_value(t, s.spent, tc.CYCLE_BOUND_MS)
	testing.expect_value(t, s.link, tc.Link.Offline)
}

@(test)
budget_guard_boundaries :: proc(t: ^testing.T) {
	testing.expect(t, tc.fits_budget(0, 3700, 3700))
	testing.expect(t, !tc.fits_budget(0, 3701, 3700))
	testing.expect(t, tc.fits_budget(3700, 0, 3700))
	testing.expect(t, !tc.fits_budget(3700, 1, 3700))
	testing.expect(t, !tc.fits_budget(1, max(u64), 3700))
	testing.expect_value(t, tc.delay_ms(0) + tc.delay_ms(1) + tc.delay_ms(2) + 3 * tc.ATTEMPT_BUDGET_MS, tc.CYCLE_BOUND_MS)
}

@(test)
counters_and_clock_never_wrap :: proc(t: ^testing.T) {
	s: tc.State
	tc.start(&s, max(u64) - 50)
	testing.expect(t, s.closed)
	testing.expect_value(t, s.notice, tc.Notice.Exhausted)

	tc.start(&s, 0)
	s.generation = max(u64)
	e := tc.step(&s, {kind = .Tick, now = 100})
	testing.expect_value(t, e.kind, tc.Effect_Kind.Retire)
	testing.expect_value(t, s.generation, max(u64))
	testing.expect(t, s.closed)

	connected(&s)
	prompt(&s)
	s.request = max(u64)
	e = tc.step(&s, {kind = .Confirm, now = 100})
	testing.expect_value(t, e.kind, tc.Effect_Kind.Retire)
	testing.expect_value(t, s.request, max(u64))
}

@(test)
one_confirmation_sends_one_fenced_cancel :: proc(t: ^testing.T) {
	s: tc.State
	connected(&s)
	tc.step(&s, {kind = .Arm, now = 100})
	e := tc.step(&s, {kind = .Confirm, now = 100})
	testing.expect_value(t, e.kind, tc.Effect_Kind.None)

	prompt(&s)
	e = tc.step(&s, {kind = .Confirm, now = 100})
	testing.expect_value(t, e.kind, tc.Effect_Kind.Cancel)
	testing.expect_value(t, e.revision, u64(5))
	testing.expect_value(t, e.target, TARGET)
	again := tc.step(&s, {kind = .Confirm, now = 100})
	testing.expect_value(t, again.kind, tc.Effect_Kind.None)
}

@(test)
confirmed_only_after_a_matching_reread :: proc(t: ^testing.T) {
	s: tc.State
	connected(&s)
	prompt(&s)
	e := tc.step(&s, {kind = .Confirm, now = 100})
	done := tc.Head{revision = 6, terminal = true}
	read := tc.step(&s, {kind = .Reply, now = 110, generation = e.generation, request = e.request, status = .Ok, target = TARGET, head = done})
	testing.expect_value(t, read.kind, tc.Effect_Kind.Read)
	testing.expect(t, s.notice != .Confirmed)
	tc.step(&s, {kind = .Reply, now = 120, generation = read.generation, request = read.request, status = .Ok, target = TARGET, head = done})
	testing.expect_value(t, s.notice, tc.Notice.Confirmed)
}

@(test)
stale_replies_and_changed_chains_are_refused :: proc(t: ^testing.T) {
	s: tc.State
	connected(&s)
	e := tc.step(&s, {kind = .Refresh, now = 200})
	before := s
	tc.step(&s, {kind = .Reply, now = 200, generation = e.generation, request = e.request - 1, status = .Ok, target = TARGET, head = {revision = 9}})
	tc.step(&s, {kind = .Reply, now = 200, generation = e.generation + 1, request = e.request, status = .Ok, target = TARGET, head = {revision = 9}})
	testing.expect_value(t, s, before)
	changed := HEAD
	changed.chain[31] = 1
	tc.step(&s, {kind = .Reply, now = 200, generation = e.generation, request = e.request, status = .Ok, target = TARGET, head = changed})
	testing.expect_value(t, s.notice, tc.Notice.Mismatch)
	testing.expect_value(t, s.view_head, HEAD)
}

@(test)
terminal_views_cannot_be_proposed :: proc(t: ^testing.T) {
	s: tc.State
	tc.start(&s, 0)
	e := tc.step(&s, {kind = .Tick, now = 100})
	tc.step(&s, {kind = .Reply, now = 100, generation = e.generation, request = e.request, status = .Ok, target = TARGET, head = {revision = 6, terminal = true}})
	tc.step(&s, {kind = .Arm, now = 100})
	testing.expect_value(t, s.phase, tc.Phase.Idle)
	testing.expect_value(t, s.notice, tc.Notice.Not_Eligible)
}

// The keys decoded from a byte string, in order.
decoded :: proc(s: ^input.State, bytes: string) -> (keys: [32]input.Control_Key, n: int) {
	for i in 0 ..< len(bytes) {
		_, key := input.control_step(s, bytes[i], 0)
		if key != .Other {
			keys[n] = key
			n += 1
		}
	}
	return
}

@(test)
control_keys_come_only_from_unframed_browse :: proc(t: ^testing.T) {
	s: input.State
	keys, n := decoded(&s, "cyn")
	testing.expect_value(t, n, 3)
	testing.expect_value(t, keys[0], input.Control_Key.Arm)
	testing.expect_value(t, keys[1], input.Control_Key.Confirm)
	testing.expect_value(t, keys[2], input.Control_Key.Back)

	_, n = decoded(&s, "\x1b[200~cyqn\x1b[201~")
	testing.expect_value(t, n, 0)
	_, n = decoded(&s, "/cyn\x07")
	testing.expect_value(t, n, 0)
	// A pending scalar consumes the byte that breaks it.
	_, n = decoded(&s, "\xe7c")
	testing.expect_value(t, n, 0)
	_, n = decoded(&s, "c")
	testing.expect_value(t, n, 1)
}
