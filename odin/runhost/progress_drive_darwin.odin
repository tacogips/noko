package runhost

// Live monitored turn (R3-F1). The coordinator is the only writer of state. It
// prepares each recovery decision on the scratch engine, rides it on one
// runstate record at one owner-token and expected-stamp check, and swaps the
// engine only after the append is acknowledged. A worker is stopped before it
// is confirmed, joined before it is replaced, and replaced inside the same pool.

import fr "../flowrun"
import rc "../recovery"
import rp "../runprogress"
import rs "../runstate"
import st "../runstore"
import sr "../sessionreport"
import sv "../sessionview"

PROGRESS_REQUEST_PREFIX :: "noko-progress-v1/runhost-1/request"
PROGRESS_REF_PREFIX :: "noko-progress-v1/runhost-1/auth-ref"

@(private)
Digest_Buf :: struct {
	buf: [640]u8,
	n:   int,
}

@(private)
digest_put :: proc(d: ^Digest_Buf, v: u64) {
	put_le(d.buf[d.n:d.n + 8], v)
	d.n += 8
}

@(private)
digest_put_key :: proc(d: ^Digest_Buf, k: rs.Key) {
	digest_put(d, k.identity.run_id)
	def := k.identity.definition
	pol := k.identity.policy
	d.n += copy(d.buf[d.n:], def[:])
	d.n += copy(d.buf[d.n:], pol[:])
	digest_put(d, k.ticket.run_id)
	digest_put(d, u64(k.ticket.serial))
	digest_put(d, u64(k.ticket.step))
	digest_put(d, u64(k.ticket.wave))
	digest_put(d, u64(k.ticket.item))
	digest_put(d, k.attempt)
}

// Canonical commitment of one recovery request. It covers every field, so a
// changed intent under the same id changes the entry that owns it.
@(private)
request_commit :: proc(req: rc.Request) -> st.Digest {
	d: Digest_Buf
	d.n = copy(d.buf[:], PROGRESS_REQUEST_PREFIX)
	digest_put(&d, req.id)
	digest_put(&d, u64(req.op))
	digest_put_key(&d, req.key)
	digest_put_key(&d, req.parent)
	digest_put(&d, req.seq)
	digest_put(&d, req.input_rev)
	digest_put(&d, req.final_bytes)
	digest_put(&d, req.auth.request)
	digest_put_key(&d, req.auth.key)
	digest_put(&d, req.auth.input_rev)
	digest_put(&d, u64(req.auth.route))
	digest_put(&d, req.auth.revision)
	digest_put(&d, req.auth.grant_ref)
	digest_put(&d, req.auth.charge_ref)
	digest_put(&d, u64(req.auth.units))
	digest_put(&d, u64(req.auth.limit))
	digest_put(&d, u64(req.progress))
	digest_put(&d, u64(req.outcome))
	digest_put(&d, u64(req.nudge))
	digest_put(&d, u64(req.ordinal))
	digest_put(&d, req.cost.present ? 1 : 0)
	digest_put(&d, req.cost.units)
	return sha256(d.buf[:d.n])
}

// A fresh nonzero reference bound to the request, route, key, input revision
// and head. The domain keeps the grant and charge references apart.
@(private)
auth_ref :: proc(domain: u8, id: u64, key: rs.Key, route: u32, input_rev, head: u64) -> u64 {
	d: Digest_Buf
	d.n = copy(d.buf[:], PROGRESS_REF_PREFIX)
	d.buf[d.n] = domain
	d.n += 1
	digest_put(&d, id)
	digest_put_key(&d, key)
	digest_put(&d, u64(route))
	digest_put(&d, input_rev)
	digest_put(&d, head)
	sum := sha256(d.buf[:d.n])
	v: u64
	for i in 0 ..< 8 {
		v |= u64(sum[i]) << (8 * u64(i))
	}
	return v | (1 << 63)
}

@(private)
input_revision :: proc(input: string) -> u64 {
	sum := sha256(transmute([]u8)input)
	v: u64
	for i in 0 ..< 8 {
		v |= u64(sum[i]) << (8 * u64(i))
	}
	return v | 1
}

@(private)
mon_route :: proc(s: ^Session) -> u32 {
	return u32(s.grant.route) + 1
}

@(private)
mon_view :: proc(s: ^Session, teardown: rc.Teardown) -> rc.View {
	return rc.View {
		identity = s.identity,
		head_revision = s.stamp.revision,
		route = mon_route(s),
		sched = &s.head.scheduler,
		active = rs.active_view(s.head),
		teardown = teardown,
	}
}

@(private)
mon_attempt :: proc(e: ^rc.Engine, key: rs.Key) -> int {
	for i in 0 ..< int(e.attempt_n) {
		if e.attempts[i].key == key {
			return i
		}
	}
	return -1
}

@(private)
mon_wait :: proc(s: ^Session, ms: u64) {
	if s.platform.wait_ms != nil {
		s.platform.wait_ms(s.platform.ctx, ms)
	} else {
		fr.native_wait_ms(ms)
	}
}

// Evaluate one request on the scratch engine. The current engine is untouched.
// Only a committed result can ride on a record.
@(private)
mon_prepare :: proc(s: ^Session, req: rc.Request, sample: rs.Sample, teardown := rc.Teardown{}) -> (rc.Result, bool) {
	m := s.mon
	if m == nil || !m.cur.ready || m.chain.engine == 0 {
		return {status = .Invalid, reason = .Malformed}, false
	}
	view := mon_view(s, teardown)
	result := rc.prepare(&m.cur, &m.next, m.cur.revision, &view, sample, req)
	return result, result.committed
}

// Export the prepared engine and attach it to the record the next append must
// carry. The image stays in the session buffer until its entry is published.
@(private)
mon_arm :: proc(
	s: ^Session, req: rc.Request, op: rs.Operation, key, engine_key: rs.Key, decision, charge: u32,
) -> bool {
	m := s.mon
	n, commit, exported := rc.export(&m.next, m.image[:])
	if !exported {
		return false
	}
	m.attach = Attach {
		active = true, op = op, key = key, engine_key = engine_key, decision = decision, charge = charge,
		request = request_commit(req), image = commit, image_size = u32(n), engine_head = m.next.head,
	}
	return true
}

// Ride a prepared engine step on one runstate record. `applied` is true only
// when the acknowledged record owned the entry and the engine swapped.
@(private)
mon_ride :: proc(
	s: ^Session, req: rc.Request, sample: rs.Sample, lost: bool, command: rs.Command,
	decision, charge: u32, engine_key: rs.Key,
) -> (adv: Adv, applied: bool) {
	m := s.mon
	if !mon_arm(s, req, command.event.op, command.event.key, engine_key, decision, charge) {
		report_error(s.out, "internal_validate")
		return .Error, false
	}
	// A replacement entry is a confirmed stop for accounting.
	if !mon_usage_pair(s, sample, decision == st.DECISION_REPLACE ? DECISION_STOP_CONFIRMED : decision) {
		m.attach = {}
		return .Error, false
	}
	want := m.next.revision
	adv = advance(s, sample, command, lost)
	m.attach = {}
	applied = adv == .Committed && m.cur.revision == want
	return
}

@(private)
mon_adv_ok :: proc(s: ^Session, adv: Adv) -> bool {
	switch adv {
	case .Error, .Unknown:
		return false
	case .Stale:
		if s.out.kind != .Error {
			report_error(s.out, "internal")
		}
		return false
	case .Committed, .Idle, .Frozen:
		return true
	}
	return true
}

// End the run from the confirmed worker. Lost leaves the uncertainty visible.
@(private)
mon_end :: proc(s: ^Session, key: rs.Key, outcome: rs.Outcome) -> bool {
	sample, lost := current_sample(s)
	adv := advance(s, sample, {event = {op = .Complete, key = key, outcome = outcome}}, lost)
	return mon_adv_ok(s, adv)
}

// A sample strictly later than the entry's last progress, so that a carrier
// record cannot be an Idle at the same millisecond. Bounded, never a loop.
@(private)
mon_fresh_sample :: proc(s: ^Session, key: rs.Key) -> (rs.Sample, bool) {
	for _ in 0 ..< PROGRESS_START_TRIES {
		sample, lost := current_sample(s)
		last: u64
		for e in rs.active_view(s.head) {
			if e.key == key {
				last = e.last_progress_ms
			}
		}
		if lost || sample.now_ms > last {
			return sample, lost
		}
		mon_wait(s, 1)
	}
	return current_sample(s)
}

Claim_Kind :: enum u8 {Launch, No_Launch, Denied, Failed}

// Prepare Claim against the actual Reserved key and commit it together with
// Dispatch. A denied claim commits nothing, so no right can be minted.
@(private)
mon_dispatch :: proc(
	s: ^Session, key: rs.Key, input: string, sample: rs.Sample, lost: bool,
) -> (adv: Adv, kind: Claim_Kind) {
	m := s.mon
	if lost || stop_wins(s, sample, lost) {
		// Cancel, time loss or the deadline wins before any claim is issued.
		return advance(s, sample, {event = {op = .Dispatch, key = key}}, lost), .Failed
	}
	if !m.cur.ready || m.chain.engine == 0 {
		report_error(s.out, "internal")
		return .Error, .Failed
	}
	id := m.cur.revision + 1
	input_rev := input_revision(input)
	head := s.stamp.revision
	route := mon_route(s)
	req := rc.Request {
		id = id, op = .Claim, key = key, input_rev = input_rev, final_bytes = u64(len(input)),
		auth = {
			request = id, key = key, input_rev = input_rev, route = route, revision = head, units = 1,
			grant_ref = auth_ref(1, id, key, route, input_rev, head),
			charge_ref = auth_ref(2, id, key, route, input_rev, head),
			limit = s.head.header.limit,
		},
	}
	result, committed := mon_prepare(s, req, sample)
	if !committed || result.status != .Applied {
		return .Idle, .Denied
	}
	launch := result.effect.kind == .Launch
	if !launch && result.reason != .Local_Overflow {
		return .Idle, .Denied
	}
	adv2, applied := mon_ride(s, req, sample, lost, {event = {op = .Dispatch, key = key}}, DECISION_CLAIM, 0, key)
	if adv2 != .Committed || !applied {
		return adv2, .Failed
	}
	if launch {
		return adv2, .Launch
	}
	return adv2, .No_Launch
}

// Register the worker that was just started. The ring is reset only here, when
// no earlier worker of the run is alive.
@(private)
mon_bind :: proc(s: ^Session, slot_idx: int, job: ^fr.Job, env: Envelope) {
	m := s.mon
	m.live = Live {
		active = true, slot = slot_idx, job = job, token = fr.job_token(job), env = env,
		bound = rp.Bound{live = true, dispatched = true, generation = env.slot_generation, key = env.key},
	}
}

@(private)
mon_sinks :: proc(s: ^Session, generation: u64, key: rs.Key) -> (fr.Start_Sink, fr.Evidence_Sink) {
	m := s.mon
	ring_reset(&m.ring, generation, key)
	return fr.Start_Sink{ctx = &m.ring, emit = progress_emit_start},
		fr.Evidence_Sink{ctx = &m.ring, emit = progress_emit_evidence}
}

// Typed evidence only. Stale envelopes change nothing and use no sequence. A
// gap or a lost event stops admission for the attempt, never forges progress.
@(private)
mon_drain :: proc(s: ^Session, now: u64) {
	m := s.mon
	live := &m.live
	// Observations of this batch count only if the batch has no gap or loss.
	batch: sv.Event_Time
	classes: sr.Recent
	classes_seq: u64
	damaged := false
	for _ in 0 ..< PROGRESS_BATCH {
		e, ok := ring_pop(&m.ring)
		if !ok {
			break
		}
		if live.closed || live.stopping {
			continue
		}
		ev := rp.Evidence{kind = e.kind, generation = e.generation, key = e.key, seq = e.seq, text_len = e.text_len}
		_, a := rp.admit(live.bound, ev, 0)
		if a == .Progress || a == .Liveness || a == .Ignored {
			batch = sv.fold_event_time(batch, e.at)
			sr.recent_push(&classes, mon_event_class(e.kind))
			classes_seq = e.seq
		}
		switch a {
		case .Progress:
			live.bound.last_seq = ev.seq
			live.pending_output = true
			live.live_ms = now
		case .Liveness:
			live.bound.last_seq = ev.seq
			live.live_ms = now
		case .Ignored:
			live.bound.last_seq = ev.seq
		case .Bad_Sequence:
			live.closed = true
			damaged = true
		case .Stale_Generation, .Stale_Key, .Inactive:
		}
	}
	if ring_lost(&m.ring) {
		live.closed = true
		damaged = true
	}
	if !damaged {
		live.pending_at = sv.fold_event_time(live.pending_at, batch)
		if classes.n > 0 {
			sr.recent_fold(&live.pending_events, classes)
			live.pending_seq = classes_seq
		}
	}
}

// The stored class of an admitted envelope. The sink never emits a heartbeat.
// An admitted one still used a sequence, so it stays coarse.
@(private)
mon_event_class :: proc "contextless" (kind: rp.Kind) -> sr.Event_Class {
	switch kind {
	case .Output: return .Output
	case .Snapshot: return .Snapshot
	case .Warning: return .Warning
	case .Usage: return .Usage
	case .Heartbeat, .Other: return .Other
	}
	return .Other
}

@(private)
mon_next_tick :: proc(s: ^Session, now: u64, delay: u64) -> u64 {
	d := delay
	if d == 0 || d > s.mon.policy.check_ms {
		d = s.mon.policy.check_ms
	}
	return now + max(d, 1)
}

// Commit the observed Start. The runstate Progress record is the carrier, so it
// waits for a strictly later millisecond than Dispatch and retries on Idle.
@(private)
mon_start :: proc(s: ^Session, sample: rs.Sample, lost: bool) -> bool {
	m := s.mon
	live := &m.live
	i := mon_attempt(&m.cur, live.env.key)
	if i < 0 {
		report_error(s.out, "internal")
		return false
	}
	req := rc.Request{id = m.cur.revision + 1, op = .Start, key = live.env.key, seq = m.cur.attempts[i].last_seq + 1}
	result, committed := mon_prepare(s, req, sample)
	if !committed || result.status != .Applied {
		return true
	}
	command := rs.Command{event = {op = .Progress, key = req.key}}
	adv, applied := mon_ride(s, req, sample, lost, command, DECISION_START, 0, req.key)
	if !mon_adv_ok(s, adv) {
		return false
	}
	if applied {
		live.start_committed = true
		live.bound.started = true
		live.next_tick_ms = mon_next_tick(s, sample.now_ms, result.delay_ms)
	}
	return true
}

// Commit coalesced output as one progress record. Only an applied Progress moves
// both clocks. A refused record leaves the pending output for the next pass.
@(private)
mon_progress :: proc(s: ^Session, sample: rs.Sample, lost: bool) -> bool {
	m := s.mon
	live := &m.live
	if !st.chain_admits(m.chain, rc.SETTLE_RESERVE) {
		// The sealed revisions that remain belong to settlement.
		live.closed = true
		live.pending_output = false
		return true
	}
	i := mon_attempt(&m.cur, live.env.key)
	if i < 0 {
		report_error(s.out, "internal")
		return false
	}
	req := rc.Request {
		id = m.cur.revision + 1, op = .Progress, key = live.env.key, seq = m.cur.attempts[i].last_seq + 1,
		progress = .Output,
	}
	result, committed := mon_prepare(s, req, sample)
	if !committed || result.status != .Applied {
		live.closed = true
		live.pending_output = false
		return true
	}
	command := rs.Command{event = {op = .Progress, key = req.key}}
	adv, applied := mon_ride(s, req, sample, lost, command, DECISION_PROGRESS, 0, req.key)
	if !mon_adv_ok(s, adv) {
		return false
	}
	if applied {
		live.pending_output = false
		live.next_tick_ms = mon_next_tick(s, sample.now_ms, result.delay_ms)
	}
	return true
}

// One recovery tick. A stall commits Stop_Attempt before any signal is sent.
@(private)
mon_tick :: proc(s: ^Session, sample: rs.Sample, lost: bool) -> bool {
	m := s.mon
	live := &m.live
	req := rc.Request{id = m.cur.revision + 1, op = .Tick}
	result, committed := mon_prepare(s, req, sample)
	if !committed {
		live.next_tick_ms = mon_next_tick(s, sample.now_ms, result.delay_ms)
		return true
	}
	if result.status != .Applied || result.effect.kind != .Stop_Attempt || result.effect.key != live.env.key {
		live.next_tick_ms = mon_next_tick(s, sample.now_ms, 0)
		return true
	}
	command := rs.Command{event = {op = .Progress, key = live.env.key}}
	adv, applied := mon_ride(s, req, sample, lost, command, DECISION_TICK, 0, live.env.key)
	if !mon_adv_ok(s, adv) {
		return false
	}
	if applied {
		live.stopping = true
		drain := min(m.policy.check_ms, PROGRESS_DRAIN_CAP_MS)
		_ = fr.effect_pool_stop_job(s.pool, live.job, live.token, drain)
	}
	return true
}

// One coordinator pass over the live worker. Cancel, time loss and the deadline
// are sampled first and win. Returns false when execution must stop.
@(private)
mon_poll :: proc(s: ^Session) -> bool {
	m := s.mon
	live := &m.live
	if !live.active {
		return true
	}
	sample, lost := current_sample(s)
	if lost || stop_wins(s, sample, lost) {
		return mon_adv_ok(s, advance(s, sample, {event = {op = .Poll}}, lost))
	}
	if live.stopping {
		mon_drain(s, sample.now_ms)
		return true
	}
	if !live.start_committed {
		if ring_started(&m.ring, live.token) {
			when RUNHOST_DRIVER {
				cut_point("cut_after_start", "-", live.env.key.attempt, s.head.revision)
			}
			return mon_start(s, sample, lost)
		}
		return true
	}
	mon_drain(s, sample.now_ms)
	if sample.now_ms < live.next_tick_ms {
		return true
	}
	if live.pending_output && !live.closed {
		return mon_progress(s, sample, lost)
	}
	return mon_tick(s, sample, lost)
}

// Map the joined worker to the runstate outcome. A verified result is the only
// success. An unknown effect state is never reported as a definite failure.
@(private)
mon_outcome :: proc(mapped: rp.Mapped, verified: bool) -> rs.Outcome {
	if verified && mapped.outcome == .Success {
		return .Success
	}
	if mapped.effects == .Unknown {
		return .Lost
	}
	#partial switch mapped.outcome {
	case .Cancelled: return .Cancelled
	case .Timeout: return .Timeout
	case .Refused, .Failed: return .Failed
	case .Internal, .None: return .Internal
	}
	return .Lost
}

// Settle one ready worker of a monitored run. The worker is joined first, so the
// slot is retired before any decision. Returns false when execution must stop.
@(private)
mon_settle :: proc(s: ^Session, slot_idx: int) -> bool {
	m := s.mon
	live := &m.live
	job := s.slots[slot_idx].job
	env := s.slots[slot_idx].env
	stopping := live.stopping
	bound := mon_usage_bound(s, slot_idx, job, env)
	fr.effect_pool_join(s.pool, job)
	when RUNHOST_DRIVER {
		cut_point("cut_before_settle", "-", env.key.attempt, s.head.revision)
	}
	mapped := rp.map_job(job.scalars)
	verified := job.n >= 0 && job.n <= fr.MAX_TEXT_BYTES && fr.job_verified(job) && fr.text_valid(job.out[:job.n])
	mon_usage_capture(s, job, env, mapped, verified, bound)
	started := ring_started(&m.ring, live.token)
	live.active = false
	ok: bool
	if stopping {
		ok = mon_stop_settle(s, env, mapped)
	} else {
		ok = mon_complete(s, slot_idx, env, mapped, verified, started)
	}
	m.report = {}
	s.slots[slot_idx].in_use = false
	s.slots[slot_idx].job = nil
	return ok
}

// A turn that ended on its own. Start is made durable first, then Complete rides
// on the settlement record. A fenced stop never reaches this path.
@(private)
mon_complete :: proc(s: ^Session, slot_idx: int, env: Envelope, mapped: rp.Mapped, verified, started: bool) -> bool {
	m := s.mon
	live := &m.live
	key := env.key
	if !live.start_committed && started {
		sample, lost := mon_fresh_sample(s, key)
		if !lost && !stop_wins(s, sample, lost) {
			if !mon_start(s, sample, lost) {
				return false
			}
		}
	}
	// The worker is joined. Its accepted final events are drained before the
	// settlement record so that their receipt time can ride on it.
	for _ in 0 ..< PROGRESS_RING / PROGRESS_BATCH {
		mon_drain(s, live.live_ms)
	}
	sample, lost := current_sample(s)
	outcome := mon_outcome(mapped, verified)
	payload: []u8
	if outcome == .Success {
		payload = s.slots[slot_idx].job.out[:s.slots[slot_idx].job.n]
	}
	if live.start_committed && !lost && !stop_wins(s, sample, lost) {
		if mon_usage_defect(s) {
			return false
		}
		i := mon_attempt(&m.cur, key)
		engine_outcome := mapped.outcome
		if !verified && engine_outcome == .Success {
			engine_outcome = .Internal
		}
		if i >= 0 && engine_outcome != .None {
			req := rc.Request {
				id = m.cur.revision + 1, op = .Complete, key = key,
				seq = m.cur.attempts[i].last_seq + 1, outcome = engine_outcome,
			}
			result, committed := mon_prepare(s, req, sample)
			if committed && (result.status == .Applied) {
				if mon_arm(s, req, .Complete, key, key, DECISION_COMPLETE, 0) {
					if !mon_usage_pair(s, sample, DECISION_COMPLETE) {
						m.attach = {}
						return false
					}
					adv := deliver(s, env, outcome, payload)
					m.attach = {}
					return mon_adv_ok(s, adv)
				}
			}
			if m.report.armed && result.reason == .Request_Capacity {
				// Never publish an unmetered success for lack of receipt room.
				report_error(s.out, "limit")
				return false
			}
		}
	}
	// No engine step for this settlement. The host record stands alone.
	adv := deliver(s, env, outcome, payload)
	return mon_adv_ok(s, adv)
}

// The worker was stopped and has been joined. Confirm the stop with independent
// teardown evidence, then replace it once or end the run. The fenced result of
// the stopped worker is never published.
@(private)
mon_stop_settle :: proc(s: ^Session, env: Envelope, mapped: rp.Mapped) -> bool {
	m := s.mon
	key := env.key
	when RUNHOST_DRIVER {
		cut_point("cut_before_confirm", "-", key.attempt, s.head.revision)
	}
	sample, lost := mon_fresh_sample(s, key)
	if lost || stop_wins(s, sample, lost) {
		return mon_adv_ok(s, advance(s, sample, {event = {op = .Poll}}, lost))
	}
	if mon_usage_defect(s) {
		return false
	}
	teardown := rc.Teardown{key = key, exited = true, joined = true, retired = true, effects = mapped.effects}
	req := rc.Request{id = m.cur.revision + 1, op = .Stop_Confirmed, key = key}
	result, committed := mon_prepare(s, req, sample, teardown)
	if !committed {
		return mon_end(s, key, .Lost)
	}
	when RUNHOST_DRIVER {
		cut_point("cut_confirm_prepared", "-", key.attempt, s.head.revision)
	}
	command := rs.Command{event = {op = .Progress, key = key}}
	if result.status != .Applied || m.next.cause == .Uncertain {
		// Unverified teardown. The denial is recorded and the run ends unknown.
		adv, _ := mon_ride(s, req, sample, lost, command, DECISION_STOP_CONFIRMED, 0, key)
		if !mon_adv_ok(s, adv) {
			return false
		}
		return mon_end(s, key, .Lost)
	}
	_, in_time := fr.remaining_ms(s.header.start_ms, sample.now_ms, s.header.deadline_ms)
	facts := rp.Stop_Facts {
		stop_confirmed = true,
		effects_safe = mapped.effects == .None_Outstanding || mapped.effects == .Reconciled,
		cancelled = sample.cancel,
		expired = !in_time,
		latched = m.next.cause != .None,
		next_eligible = m.next.next == .Rerun,
		old_attempt = m.next.attempt_n,
		attempt_bound = m.manifest.max_attempts,
		allowance_used = m.next.allowance_used,
		max_replacements = m.policy.max_replacements,
		root_used = u32(min(u64(s.head.scheduler.used) + m.chain.charged, u64(max(u32)))),
		root_limit = s.head.header.limit,
	}
	deny := rp.replacement_allowed(facts)
	room := st.chain_admits(m.chain, rc.SETTLE_RESERVE) && m.chain.replaced < m.manifest.max_replacements
	if deny == .None && room {
		cmd := rs.Command{event = {op = .Replace_Reserve, key = key}}
		adv, applied := mon_ride(s, req, sample, lost, cmd, st.DECISION_REPLACE, 1, rs.Key{})
		if !mon_adv_ok(s, adv) {
			return false
		}
		if applied {
			return true // the successor is Reserved and waits for its own claim
		}
		if is_terminal(s) {
			return true
		}
		return mon_end(s, key, .Timeout)
	}
	// No successor is allowed. The confirmed stop is recorded, then the run ends
	// as a definite timeout because nothing is outstanding.
	adv, _ := mon_ride(s, req, sample, lost, command, DECISION_STOP_CONFIRMED, 0, key)
	if !mon_adv_ok(s, adv) {
		return false
	}
	if is_terminal(s) {
		return true
	}
	return mon_end(s, key, .Timeout)
}
