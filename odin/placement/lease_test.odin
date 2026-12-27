#+test

package placement

import "core:testing"

@(private)
lease_fixture :: proc(t: ^testing.T, caps: u8 = 2) -> (Lease_State, [2]Lease_Evidence, Lease_Input) {
	config := Lease_Config{
		realm = {0 = 1}, boot = {0 = 2}, peers = {{{0 = 'a'}, true}, {{0 = 'b'}, true}},
		policy = 7, policy_digest = {0 = 3}, image = {0 = 4}, attempt_cap = caps, charge_cap = caps,
	}
	s: Lease_State
	testing.expect_value(t, lease_step(&s, {kind = .Open, config = config, boot = config.boot, epoch = 1}).decision, Decision.Opened)
	evidence := [2]Lease_Evidence{
		{{0 = 'a'}, {0 = 11}, {0 = 21}, 1, 7, {0 = 3}, {0 = 4}, 1, true},
		{{0 = 'b'}, {0 = 12}, {0 = 22}, 1, 7, {0 = 3}, {0 = 4}, 1, true},
	}
	for e in evidence {
		testing.expect_value(t, lease_step(&s, {kind = .Join, boot = config.boot, evidence = e}).decision, Decision.Accepted)
	}
	return s, evidence, Lease_Input{{0 = 9}, 1, 8, {0 = 5}, {0 = 6}}
}

@(private)
lease_expect :: proc(t: ^testing.T, s: ^Lease_State, e: Lease_Event, decision: Decision, effect: Lease_Effect = .None) {
	event := e
	event.boot = s.config.boot
	reply := lease_step(s, event)
	testing.expect_value(t, reply.decision, decision)
	testing.expect_value(t, reply.effect, effect)
	testing.expect(t, lease_invariant(s))
}

@(test)
lease_expiry_takeover_requires_stop :: proc(t: ^testing.T) {
	s, e, input := lease_fixture(t)
	lease_expect(t, &s, {kind = .Reserve, peer = e[0].peer, input = input, native_consent = true}, .Reserved, .Assign)
	old := s.tuple
	lease_expect(t, &s, {kind = .Ready, evidence = e[1], tuple = old}, .Fenced)
	changed := old
	changed.input.input_digest[0] += 1
	lease_expect(t, &s, {kind = .Ready, evidence = e[0], tuple = changed}, .Fenced)
	lease_expect(t, &s, {kind = .Ready, evidence = e[0], tuple = old}, .Accepted)
	lease_expect(t, &s, {kind = .Authorize, evidence = e[0], tuple = old}, .Authorized, .Go)
	lease_expect(t, &s, {kind = .Authorize, evidence = e[0], tuple = old}, .Duplicate)
	lease_expect(t, &s, {kind = .Disconnect, evidence = e[0]}, .Accepted)
	testing.expect_value(t, s.batch.owner[0], i8(0))
	at := old.binding.deadline
	view, ok := lease_view(&s, e[0].peer, at, 0)
	testing.expect(t, ok && view.expired && view.occupied && view.liveness == .Disconnected)
	lease_expect(t, &s, {kind = .Tick, now = at}, .Marked_Lost, .Stop)
	lease_expect(t, &s, {kind = .Takeover, now = at, epoch = 2}, .Epoch_Advanced, .Stop)
	lease_expect(t, &s, {kind = .Join, now = at, evidence = e[0]}, .Fenced)
	for &peer in e {
		peer.epoch = 2
		peer.session[0] += 2
		lease_expect(t, &s, {kind = .Join, now = at, evidence = peer}, .Accepted)
	}
	try_b := Lease_Event{kind = .Reserve, now = at, peer = e[1].peer, input = input, native_consent = true}
	lease_expect(t, &s, try_b, .Refused_State)
	lease_expect(t, &s, {kind = .Result, now = at, evidence = e[0], tuple = old, digest = {0 = 12}}, .Fenced)
	lease_expect(t, &s, {kind = .Challenge, now = at, evidence = e[0], tuple = old, challenge = {0 = 30}}, .Accepted, .Stop)
	lease_expect(t, &s, {kind = .Stopped, now = at, evidence = e[1], tuple = old, challenge = {0 = 30}}, .Fenced)
	lease_expect(t, &s, {kind = .Stopped, now = at, evidence = e[0], tuple = old, challenge = {0 = 31}}, .Fenced)
	lease_expect(t, &s, {kind = .Stopped, now = at, evidence = e[0], tuple = old, challenge = {0 = 30}}, .Retry_Queued)
	lease_expect(t, &s, try_b, .Reserved, .Assign)
	fresh := s.tuple
	testing.expect_value(t, fresh.binding.attempt, u8(2))
	testing.expect_value(t, fresh.binding.epoch, u32(2))
	lease_expect(t, &s, {kind = .Ready, now = at, evidence = e[1], tuple = fresh}, .Accepted)
	lease_expect(t, &s, {kind = .Authorize, now = at, evidence = e[1], tuple = fresh}, .Authorized, .Go)
	lease_expect(t, &s, {kind = .Result, now = at, evidence = e[0], tuple = old, digest = {0 = 12}}, .Fenced)
	lease_expect(t, &s, {kind = .Result, now = at, evidence = e[1], tuple = fresh, digest = {0 = 13}}, .Published, .Ack)
	lease_expect(t, &s, {kind = .Result, now = at, evidence = e[1], tuple = fresh, digest = {0 = 13}}, .Duplicate, .Ack)
	lease_expect(t, &s, {kind = .Result, now = at, evidence = e[1], tuple = fresh, digest = {0 = 12}}, .Conflict)
	testing.expect_value(t, s.batch.charges, u8(2))
	testing.expect_value(t, s.batch.jobs[0].published, u8(1))
}

@(test)
lease_equal_deadline_and_cancel_veto :: proc(t: ^testing.T) {
	s, e, input := lease_fixture(t)
	lease_expect(t, &s, {kind = .Reserve, peer = e[0].peer, input = input, native_consent = true}, .Reserved, .Assign)
	tuple := s.tuple
	lease_expect(t, &s, {kind = .Ready, evidence = e[0], tuple = tuple}, .Accepted)
	for at := u64(500); at <= tuple.binding.deadline; at += 500 {
		lease_expect(t, &s, {kind = .Contact, now = at, evidence = e[0]}, .Accepted)
	}
	at := tuple.binding.deadline
	lease_expect(t, &s, {kind = .Authorize, now = at, evidence = e[0], tuple = tuple}, .Refused_Late)
	lease_expect(t, &s, {kind = .Cancel, now = at, peer = e[0].peer}, .Cancel_Recorded, .Stop)
	lease_expect(t, &s, {kind = .Authorize, now = at, evidence = e[0], tuple = tuple}, .Refused_Cancelled)
	lease_expect(t, &s, {kind = .Tick, now = at}, .Marked_Lost, .Stop)
	lease_expect(t, &s, {kind = .Challenge, now = at, evidence = e[0], tuple = tuple, challenge = {0 = 30}}, .Accepted, .Stop)
	lease_expect(t, &s, {kind = .Stopped, now = at, evidence = e[0], tuple = tuple, challenge = {0 = 30}}, .Cancelled_Job)
	testing.expect_value(t, s.batch.charges, u8(0))
}

@(test)
lease_distinct_policy_image_instance_and_consent :: proc(t: ^testing.T) {
	s, e, input := lease_fixture(t, 1)
	wrong := e[0]
	wrong.instance[0] += 1
	lease_expect(t, &s, {kind = .Join, evidence = wrong}, .Fenced)
	wrong = e[0]
	wrong.policy_digest[0] += 1
	lease_expect(t, &s, {kind = .Contact, evidence = wrong}, .Fenced)
	wrong = e[0]
	wrong.image[0] += 1
	lease_expect(t, &s, {kind = .Contact, evidence = wrong}, .Fenced)
	lease_expect(t, &s, {kind = .Disconnect, evidence = e[0]}, .Accepted)
	no_native := e[0]
	no_native.native = false
	no_native.session[0] += 2
	lease_expect(t, &s, {kind = .Join, evidence = no_native}, .Accepted)
	lease_expect(t, &s, {kind = .Reserve, peer = e[0].peer, input = input, native_consent = true}, .Refused_State)
	lease_expect(t, &s, {kind = .Reserve, peer = e[1].peer, input = input, native_consent = false}, .Refused_State)
	lease_expect(t, &s, {kind = .Reserve, peer = e[1].peer, input = input, native_consent = true}, .Reserved, .Assign)
	tuple := s.tuple
	lease_expect(t, &s, {kind = .Lose, tuple = tuple}, .Marked_Lost, .Stop)
	lease_expect(t, &s, {kind = .Challenge, evidence = e[1], tuple = tuple, challenge = {0 = 30}}, .Accepted, .Stop)
	lease_expect(t, &s, {kind = .Stopped, evidence = e[1], tuple = tuple, challenge = {0 = 30}}, .Retry_Queued)
	lease_expect(t, &s, {kind = .Reserve, peer = e[1].peer, input = input, native_consent = true}, .Refused_Limit)
}

@(test)
lease_refuses_clock_regression_boot_change_and_deadline_overflow :: proc(t: ^testing.T) {
	s, peers, input := lease_fixture(t)
	edge := u64(max(i64)) - ATTEMPT_MS - LEASE_CHILD_GRACE_MS + 1
	lease_expect(t, &s, {kind = .Join, evidence = peers[0], now = edge}, .Accepted)
	lease_expect(t, &s, {kind = .Reserve, peer = peers[0].peer, input = input, native_consent = true, now = edge},
		.Refused_Limit)
	before := s
	e := Lease_Event{kind = .Takeover, epoch = 2, now = edge, boot = {0 = 3}}
	testing.expect_value(t, lease_step(&s, e).decision, Decision.Invalid)
	e.boot, e.now = s.config.boot, edge - 1
	testing.expect_value(t, lease_step(&s, e).decision, Decision.Invalid)
	e.now = max(u64)
	testing.expect_value(t, lease_step(&s, e).decision, Decision.Invalid)
	testing.expect(t, s == before)
	lease_expect(t, &s, {kind = .Takeover, now = edge, epoch = max(u32)}, .Epoch_Advanced)
	lease_expect(t, &s, {kind = .Takeover, now = edge, epoch = 0}, .Invalid)
	testing.expect_value(t, s.batch.epoch, max(u32))
}
