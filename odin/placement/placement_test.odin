#+test
package placement

import "core:testing"

@(private = "file")
dg :: proc(x: u8) -> Digest {
	d: Digest
	d[0] = x
	return d
}

@(private = "file")
opened :: proc(n: u8) -> State {
	s: State
	d, _, _ := step(&s, Event{kind = .Open, n = n, epoch = 1})
	assert(d == .Opened)
	return s
}

@(private = "file")
reserve :: proc(s: ^State, now: u64) -> Binding {
	d, e, b := step(s, Event{kind = .Schedule, now = now})
	assert(d == .Reserved && e == .Launch)
	return b
}

@(private = "file")
charge :: proc(s: ^State, b: Binding) {
	d1, _, _ := step(s, Event{kind = .Ready, b = b})
	assert(d1 == .Accepted)
	d2, e2, _ := step(s, Event{kind = .Authorize, b = b, now = 1})
	assert(d2 == .Authorized && e2 == .Send_Go)
}

@(test)
schedule_assigns_lowest_job_to_lowest_slot :: proc(t: ^testing.T) {
	s := opened(3)
	b0 := reserve(&s, 10)
	b1 := reserve(&s, 10)
	testing.expect_value(t, b0.idx, 0)
	testing.expect_value(t, b0.slot, 0)
	testing.expect_value(t, b1.idx, 1)
	testing.expect_value(t, b1.slot, 1)
	testing.expect_value(t, b1.deadline, 10 + ATTEMPT_MS)
	testing.expect(t, b0.gen != b1.gen)
	d, _, _ := step(&s, Event{kind = .Schedule, now = 10})
	testing.expect_value(t, d, Decision.Idle)
	testing.expect(t, invariant(&s))
}

@(test)
stale_generation_and_foreign_binding_are_fenced :: proc(t: ^testing.T) {
	s := opened(1)
	b := reserve(&s, 0)
	old := b
	old.gen -= 1
	d, _, _ := step(&s, Event{kind = .Ready, b = old})
	testing.expect_value(t, d, Decision.Fenced)
	wrong := b
	wrong.slot = 1
	d, _, _ = step(&s, Event{kind = .Authorize, b = wrong, now = 1})
	testing.expect_value(t, d, Decision.Fenced)
	other := b
	other.epoch += 1
	d, _, _ = step(&s, Event{kind = .Result, b = other, now = 1, code = 1, digest = dg(1)})
	testing.expect_value(t, d, Decision.Fenced)
	testing.expect_value(t, s.jobs[0].phase, Phase.Reserved)
}

@(test)
charge_happens_once_and_go_is_never_resent :: proc(t: ^testing.T) {
	s := opened(1)
	b := reserve(&s, 0)
	charge(&s, b)
	d, e, _ := step(&s, Event{kind = .Authorize, b = b, now = 2})
	testing.expect_value(t, d, Decision.Duplicate)
	testing.expect_value(t, e, Effect.None)
	testing.expect_value(t, s.charges, 1)
	testing.expect(t, invariant(&s))
}

@(test)
authorize_refuses_cancel_and_deadline_without_charge :: proc(t: ^testing.T) {
	s := opened(2)
	b0 := reserve(&s, 0)
	b1 := reserve(&s, 0)
	_, _, _ = step(&s, Event{kind = .Ready, b = b0})
	_, _, _ = step(&s, Event{kind = .Ready, b = b1})
	d, _, _ := step(&s, Event{kind = .Authorize, b = b0, now = ATTEMPT_MS})
	testing.expect_value(t, d, Decision.Refused_Late)
	_, _, _ = step(&s, Event{kind = .Cancel})
	d, _, _ = step(&s, Event{kind = .Authorize, b = b1, now = 1})
	testing.expect_value(t, d, Decision.Refused_Cancelled)
	testing.expect_value(t, s.charges, 0)
}

@(test)
result_publishes_once_and_conflicts_are_refused :: proc(t: ^testing.T) {
	s := opened(1)
	b := reserve(&s, 0)
	charge(&s, b)
	d, e, _ := step(&s, Event{kind = .Result, b = b, now = 5, code = 7, digest = dg(9)})
	testing.expect_value(t, d, Decision.Published)
	testing.expect_value(t, e, Effect.Ack)
	d, e, _ = step(&s, Event{kind = .Result, b = b, now = ATTEMPT_MS + 9, code = 7, digest = dg(9)})
	testing.expect_value(t, d, Decision.Duplicate)
	testing.expect_value(t, e, Effect.Ack)
	d, _, _ = step(&s, Event{kind = .Result, b = b, now = 6, code = 8, digest = dg(9)})
	testing.expect_value(t, d, Decision.Conflict)
	d, _, _ = step(&s, Event{kind = .Result, b = b, now = 6, code = 7, digest = dg(1)})
	testing.expect_value(t, d, Decision.Conflict)
	testing.expect_value(t, s.jobs[0].code, 7)
	testing.expect_value(t, s.jobs[0].published, 1)
	testing.expect(t, invariant(&s))
}

@(test)
cancel_outranks_a_staged_result :: proc(t: ^testing.T) {
	s := opened(2)
	b := reserve(&s, 0)
	charge(&s, b)
	d, e, _ := step(&s, Event{kind = .Cancel})
	testing.expect_value(t, d, Decision.Cancel_Recorded)
	testing.expect_value(t, e, Effect.Send_Stop)
	testing.expect_value(t, s.jobs[1].phase, Phase.Cancelled)
	d, e, _ = step(&s, Event{kind = .Result, b = b, now = 1, code = 1, digest = dg(1)})
	testing.expect_value(t, d, Decision.Rejected_Cancelled)
	testing.expect_value(t, e, Effect.Send_Stop)
	testing.expect_value(t, s.jobs[0].published, 0)
	// The charge stands and the active binding is retained until a verified stop.
	testing.expect_value(t, s.charges, 1)
	testing.expect_value(t, s.owner[0], 0)
	d, _, _ = step(&s, Event{kind = .Stopped, b = b})
	testing.expect_value(t, d, Decision.Cancelled_Job)
	testing.expect(t, settled(&s))
	testing.expect_value(t, s.charges, 1)
	testing.expect(t, invariant(&s))
}

@(test)
result_at_the_deadline_is_late :: proc(t: ^testing.T) {
	s := opened(1)
	b := reserve(&s, 100)
	charge(&s, b)
	d, _, _ := step(&s, Event{kind = .Result, b = b, now = b.deadline, code = 1, digest = dg(1)})
	testing.expect_value(t, d, Decision.Rejected_Late)
	d, _, _ = step(&s, Event{kind = .Result, b = b, now = b.deadline - 1, code = 1, digest = dg(1)})
	testing.expect_value(t, d, Decision.Published)
}

@(test)
lost_work_keeps_its_slot_until_a_verified_stop :: proc(t: ^testing.T) {
	s := opened(1)
	b := reserve(&s, 0)
	charge(&s, b)
	d, e, _ := step(&s, Event{kind = .Lost, b = b})
	testing.expect_value(t, d, Decision.Marked_Lost)
	testing.expect_value(t, e, Effect.Send_Stop)
	// Expiry and EOF prove nothing. Nothing can be scheduled while the slot is held.
	d, _, _ = step(&s, Event{kind = .Schedule, now = 99999})
	testing.expect_value(t, d, Decision.Idle)
	d, _, _ = step(&s, Event{kind = .Result, b = b, now = 1, code = 1, digest = dg(1)})
	testing.expect_value(t, d, Decision.Refused_State)
	d, _, _ = step(&s, Event{kind = .Stopped, b = b})
	testing.expect_value(t, d, Decision.Retry_Queued)
	b2 := reserve(&s, 100)
	testing.expect_value(t, b2.attempt, 2)
	testing.expect(t, b2.gen > b.gen)
	// The first attempt was charged and stays charged.
	testing.expect_value(t, s.charges, 1)
	d, _, _ = step(&s, Event{kind = .Result, b = b, now = 101, code = 1, digest = dg(1)})
	testing.expect_value(t, d, Decision.Fenced)
}

@(test)
second_loss_exhausts_the_job :: proc(t: ^testing.T) {
	s := opened(1)
	for _ in 0 ..< MAX_ATTEMPTS {
		b := reserve(&s, 0)
		charge(&s, b)
		_, _, _ = step(&s, Event{kind = .Lost, b = b})
		_, _, _ = step(&s, Event{kind = .Stopped, b = b})
	}
	testing.expect_value(t, s.jobs[0].phase, Phase.Exhausted)
	testing.expect_value(t, s.charges, 2)
	d, _, _ := step(&s, Event{kind = .Schedule, now = 1})
	testing.expect_value(t, d, Decision.Idle)
	testing.expect(t, settled(&s))
	testing.expect(t, invariant(&s))
}

@(test)
takeover_fences_old_traffic_and_requires_a_stop :: proc(t: ^testing.T) {
	s := opened(2)
	b := reserve(&s, 0)
	charge(&s, b)
	d, _, _ := step(&s, Event{kind = .Takeover, epoch = 1})
	testing.expect_value(t, d, Decision.Invalid)
	d, _, _ = step(&s, Event{kind = .Takeover, epoch = 2})
	testing.expect_value(t, d, Decision.Epoch_Advanced)
	testing.expect_value(t, s.jobs[0].phase, Phase.Lost)
	d, _, _ = step(&s, Event{kind = .Result, b = b, now = 1, code = 1, digest = dg(1)})
	testing.expect_value(t, d, Decision.Refused_State)
	d, _, _ = step(&s, Event{kind = .Stopped, b = b})
	testing.expect_value(t, d, Decision.Retry_Queued)
	b2 := reserve(&s, 5)
	testing.expect_value(t, b2.epoch, 2)
	testing.expect(t, invariant(&s))
}

@(test)
done_job_keeps_its_slot_until_stop :: proc(t: ^testing.T) {
	s := opened(2)
	b := reserve(&s, 0)
	charge(&s, b)
	_, _, _ = step(&s, Event{kind = .Result, b = b, now = 1, code = 3, digest = dg(3)})
	b1 := reserve(&s, 1)
	testing.expect_value(t, b1.slot, 1)
	d, _, _ := step(&s, Event{kind = .Stopped, b = b})
	testing.expect_value(t, d, Decision.Stop_Freed)
	testing.expect_value(t, s.jobs[0].phase, Phase.Done)
	testing.expect_value(t, s.owner[0], -1)
}

@(test)
charge_limit_refuses_without_charging :: proc(t: ^testing.T) {
	s := opened(1)
	b := reserve(&s, 0)
	_, _, _ = step(&s, Event{kind = .Ready, b = b})
	s.charges = MAX_CHARGES
	// Keep the invariant honest for the other jobs by charging this job's share elsewhere.
	d, _, _ := step(&s, Event{kind = .Authorize, b = b, now = 1})
	testing.expect_value(t, d, Decision.Refused_Limit)
	testing.expect_value(t, s.jobs[0].charged, 0)
}

@(test)
invalid_open_and_events_before_open_are_refused :: proc(t: ^testing.T) {
	s: State
	d, _, _ := step(&s, Event{kind = .Open, n = 0, epoch = 1})
	testing.expect_value(t, d, Decision.Invalid)
	d, _, _ = step(&s, Event{kind = .Open, n = MAX_JOBS + 1, epoch = 1})
	testing.expect_value(t, d, Decision.Invalid)
	d, _, _ = step(&s, Event{kind = .Cancel})
	testing.expect_value(t, d, Decision.Invalid)
	d, _, _ = step(&s, Event{kind = .Schedule})
	testing.expect_value(t, d, Decision.Idle)
	s = opened(1)
	d, _, _ = step(&s, Event{kind = .Open, n = 2, epoch = 5})
	testing.expect_value(t, d, Decision.Invalid)
	testing.expect_value(t, s.n, 1)
}

// A deterministic pseudo random walk over all event kinds. Receipts never change
// once published, counters never decrease and the invariant holds at every step.
@(test)
random_walks_keep_receipts_unique_and_charges_monotone :: proc(t: ^testing.T) {
	for seed in u64(1) ..= 40 {
		x := seed * 0x9E3779B97F4A7C15 + 1
		s := opened(u8(1 + seed % 5))
		prev := s
		bindings: [8]Binding
		for round in 0 ..< 400 {
			x ~= x << 13
			x ~= x >> 7
			x ~= x << 17
			ev := Event {
				kind   = Kind(1 + x % 8),
				now    = (x >> 8) % 12000,
				code   = u16((x >> 20) % 3),
				digest = dg(u8((x >> 24) % 2)),
				epoch  = s.epoch + 1,
			}
			pick := int((x >> 32) % 8)
			if pick < len(bindings) && bindings[pick].attempt > 0 && (x >> 40) % 4 != 0 {
				ev.b = bindings[pick]
			} else {
				ev.b = s.jobs[(x >> 44) % u64(s.n)].b
			}
			d, _, b := step(&s, ev)
			if d == .Reserved {bindings[(x >> 52) % 8] = b}
			testing.expectf(t, invariant(&s), "seed %d round %d", seed, round)
			testing.expect(t, s.charges >= prev.charges && s.launches >= prev.launches)
			for i in 0 ..< int(s.n) {
				if prev.jobs[i].phase == .Done {
					testing.expect(t, s.jobs[i].phase == .Done && s.jobs[i].code == prev.jobs[i].code && s.jobs[i].digest == prev.jobs[i].digest)
				}
				if terminal(prev.jobs[i].phase) {testing.expect_value(t, s.jobs[i].phase, prev.jobs[i].phase)}
				testing.expect(t, s.jobs[i].charged >= prev.jobs[i].charged)
			}
			prev = s
		}
	}
}
