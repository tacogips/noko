#+test
#+build darwin
package runhost

// Paired engine and Usage publication over a real private host directory. The
// recovery engine is real. Journal acknowledgement is simulated by pg_append.

import fr "../flowrun"
import rc "../recovery"
import rs "../runstate"
import st "../runstore"
import sv "../sessionview"
import "core:sys/posix"
import "core:testing"

@(private = "file")
Clock_Fixture :: struct {
	pg:      ^Pg_Fixture,
	digests: [st.MONITOR_MAX_REVISION + 1]st.Digest,
	head:    u64,
}

@(private = "file")
clock_view :: proc(fx: ^Clock_Fixture, sched: ^fr.Sched, active: []rs.Active) -> rc.View {
	s := &fx.pg.s
	return {identity = s.identity, head_revision = s.stamp.revision, route = mon_route(s), sched = sched, active = active}
}

@(private = "file")
clock_record :: proc(fx: ^Clock_Fixture, now_ms: u64) -> rs.Record {
	return {identity = fx.pg.header.identity, expected = fx.head, revision = fx.head + 1, now_ms = now_ms, event = {op = .Poll}}
}

@(private = "file")
clock_append :: proc(t: ^testing.T, fx: ^Clock_Fixture, record: rs.Record) {
	d: st.Digest
	pg_append(t, fx.pg, record, &d)
	fx.head = record.revision
	fx.digests[fx.head] = d
}

// Prepare one engine request and attach it to the next poll record.
@(private = "file")
clock_prepare :: proc(t: ^testing.T, fx: ^Clock_Fixture, phase: rs.Active_Phase, req: rc.Request, now_ms: u64, decision: u32) {
	s := &fx.pg.s
	m := s.mon
	sched := fr.Sched{admitted = true, run_id = 7, limit = fx.pg.header.limit, phase = .Running}
	sched.used = 1
	sched.live[0], sched.live_n = fx.pg.key.ticket, 1
	active := [1]rs.Active{{key = fx.pg.key, phase = phase, reservation_revision = 2}}
	view := clock_view(fx, &sched, active[:])
	result := rc.prepare(&m.cur, &m.next, m.cur.revision, &view, {now_ms = now_ms}, req)
	testing.expect_value(t, result.status, rc.Status.Applied)
	testing.expect(t, mon_arm(s, req, .Poll, {}, fx.pg.key, decision, 0))
}

// Claim the reserved key as the live dispatch does, riding on a poll record.
@(private = "file")
clock_claim :: proc(t: ^testing.T, fx: ^Clock_Fixture, now_ms: u64) {
	s := &fx.pg.s
	m := s.mon
	id := m.cur.revision + 1
	input := "prompt"
	input_rev := input_revision(input)
	route, head := mon_route(s), s.stamp.revision
	claim := rc.Request {
		id = id, op = .Claim, key = fx.pg.key, input_rev = input_rev, final_bytes = u64(len(input)),
		auth = {
			request = id, key = fx.pg.key, input_rev = input_rev, route = route, revision = head, units = 1,
			grant_ref = auth_ref(1, id, fx.pg.key, route, input_rev, head),
			charge_ref = auth_ref(2, id, fx.pg.key, route, input_rev, head),
			limit = fx.pg.header.limit,
		},
	}
	clock_prepare(t, fx, .Reserved, claim, now_ms, DECISION_CLAIM)
	clock_append(t, fx, clock_record(fx, now_ms))
}

// Reserve and claim, then a timed single Start entry.
@(private = "file")
clock_start :: proc(t: ^testing.T) -> ^Clock_Fixture {
	fx := new(Clock_Fixture)
	fx.pg = pg_new(t)
	pg_arm(t, fx.pg)
	s := &fx.pg.s
	s.identity = fx.pg.header.identity
	s.head = new(rs.Workspace)
	s.out = new(Report)
	s.stamp = {identity = fx.pg.header.identity, revision = 1, digest = pg_digest(1)}
	fx.digests[1], fx.head = pg_digest(1), 1
	clock_append(t, fx, pg_reserve_record(fx.pg))
	m := s.mon
	m.live.env.key = fx.pg.key
	clock_claim(t, fx, 155)
	m.live.pending_at = {true, 400}
	start := rc.Request{id = m.cur.revision + 1, op = .Start, key = fx.pg.key, seq = 1}
	clock_prepare(t, fx, .Reserved, start, 160, DECISION_START)
	clock_append(t, fx, clock_record(fx, 160))
	testing.expect_value(t, m.chain.observed_ms, u64(400))
	return fx
}

@(private = "file")
clock_free :: proc(fx: ^Clock_Fixture) {
	free(fx.pg.s.head)
	free(fx.pg.s.out)
	pg_free(fx.pg)
	free(fx)
}

// Arm a Complete with its trailing Usage step.
@(private = "file")
clock_complete :: proc(t: ^testing.T, fx: ^Clock_Fixture) {
	s := &fx.pg.s
	m := s.mon
	done := rc.Request{id = m.cur.revision + 1, op = .Complete, key = fx.pg.key, seq = 2, outcome = .Success}
	clock_prepare(t, fx, .Dispatched, done, 170, DECISION_COMPLETE)
	m.report = {armed = true, key = fx.pg.key, cost = {present = true, units = 250000000}}
	testing.expect(t, mon_usage_pair(s, {now_ms = 170}, DECISION_COMPLETE))
	testing.expect(t, m.attach.paired)
}

// Rebuild the selected prefix into a separate state, as a reopen would.
@(private = "file")
clock_reopen :: proc(fx: ^Clock_Fixture) -> (^Progress_State, st.Reason) {
	s := &fx.pg.s
	fresh := new(Progress_State)
	fresh.manifest, fresh.commit, fresh.policy = s.mon.manifest, s.mon.commit, s.mon.policy
	r := progress_load_chain(s.host_fd, s.device, fresh, fx.digests[:], fx.head)
	if r == .None {
		r = progress_restore_head(s.host_fd, s.device, s.header, fresh)
	}
	return fresh, r
}

@(private = "file")
clock_agrees :: proc(t: ^testing.T, fx: ^Clock_Fixture, loc := #caller_location) {
	m := fx.pg.s.mon
	fresh, r := clock_reopen(fx)
	defer free(fresh)
	testing.expect_value(t, r, st.Reason.None, loc = loc)
	testing.expect(t, fresh.chain == m.chain, loc = loc)
	testing.expect(t, fresh.key == m.key, loc = loc)
	testing.expect_value(t, fresh.cur.revision, m.cur.revision, loc = loc)
}

@(test)
pair_clock_refused_final_image_keeps_the_old_prefix :: proc(t: ^testing.T) {
	fx := clock_start(t)
	defer clock_free(fx)
	s := &fx.pg.s
	m := s.mon
	clock_complete(t, fx)
	before, revision := m.chain, m.cur.revision

	// A different immutable file already holds the final image name.
	size := int(m.attach.usage.image_size)
	junk := make([]u8, size)
	defer delete(junk)
	copy(junk, m.usage_image[:size])
	junk[0] ~= 1
	nbuf: [PROGRESS_NAME_BYTES]u8
	name := progress_image_name(&nbuf, m.attach.usage.image)
	testing.expect_value(t, write_immutable(s.host_fd, name, junk, s.device), st.Reason.None)

	record := clock_record(fx, 170)
	testing.expect_value(t, progress_pre_append(s, {now_ms = 170}, record), st.Reason.Corrupt)
	testing.expect(t, !m.has_pending && !m.attach.active)
	testing.expect(t, m.chain == before && m.cur.revision == revision)
	clock_agrees(t, fx)
}

@(test)
pair_clock_single_pair_single_reopens_with_one_charge :: proc(t: ^testing.T) {
	fx := clock_start(t)
	defer clock_free(fx)
	s := &fx.pg.s
	m := s.mon
	clock_agrees(t, fx)

	m.live.pending_at = {true, 500}
	clock_complete(t, fx)
	engine, charged := m.chain.engine, m.chain.charged
	clock_append(t, fx, clock_record(fx, 170))
	testing.expect_value(t, m.chain.engine, engine + 2)
	testing.expect_value(t, m.chain.charged, charged)
	// A Complete can be the only carrier of a callback time, so the pair commits it.
	testing.expect_value(t, m.chain.observed_ms, u64(500))
	testing.expect(t, m.live.pending_at == sv.Event_Time{})
	clock_agrees(t, fx)

	clock_append(t, fx, clock_record(fx, 180))
	testing.expect_value(t, m.chain.observed_ms, u64(500))
	m.live.pending_at = {true, 300}
	clock_append(t, fx, clock_record(fx, 190))
	testing.expect_value(t, m.chain.observed_ms, u64(500))
	clock_agrees(t, fx)
}

@(test)
pair_clock_missing_final_image_fails_without_fallback :: proc(t: ^testing.T) {
	fx := clock_start(t)
	defer clock_free(fx)
	s := &fx.pg.s
	clock_complete(t, fx)
	final := s.mon.attach.usage.image
	clock_append(t, fx, clock_record(fx, 170))
	clock_agrees(t, fx)

	nbuf: [PROGRESS_NAME_BYTES]u8
	cbuf, named := name_buffer(progress_image_name(&nbuf, final))
	testing.expect(t, named && posix.unlinkat(posix.FD(s.host_fd), cname_of(&cbuf), {}) == .OK)
	fresh, r := clock_reopen(fx)
	defer free(fresh)
	testing.expect_value(t, r, st.Reason.Incomplete)
}

@(test)
pair_clock_missing_primary_image_fails_without_fallback :: proc(t: ^testing.T) {
	fx := clock_start(t)
	defer clock_free(fx)
	s := &fx.pg.s
	clock_complete(t, fx)
	primary := s.mon.attach.image
	clock_append(t, fx, clock_record(fx, 170))
	clock_agrees(t, fx)

	nbuf: [PROGRESS_NAME_BYTES]u8
	cbuf, named := name_buffer(progress_image_name(&nbuf, primary))
	testing.expect(t, named && posix.unlinkat(posix.FD(s.host_fd), cname_of(&cbuf), {}) == .OK)
	fresh, r := clock_reopen(fx)
	defer free(fresh)
	testing.expect_value(t, r, st.Reason.Incomplete)
}

// The same pair prepared again keeps its first time. A later callback stays
// pending for a later record.
@(test)
pair_clock_retry_reuses_the_frozen_pair :: proc(t: ^testing.T) {
	fx := clock_start(t)
	defer clock_free(fx)
	s := &fx.pg.s
	m := s.mon
	record := clock_record(fx, 170)

	m.live.pending_at = {true, 500}
	clock_complete(t, fx)
	testing.expect_value(t, progress_pre_append(s, {now_ms = 170}, record), st.Reason.None)
	m.live.pending_at = {true, 600}
	clock_complete(t, fx)
	testing.expect_value(t, progress_pre_append(s, {now_ms = 170}, record), st.Reason.None)

	digest, ok := st.record_digest(s.stamp.digest, record)
	testing.expect(t, ok)
	s.stamp = {identity = fx.pg.header.identity, revision = record.revision, digest = digest}
	testing.expect_value(t, progress_post_append(s), st.Reason.None)
	fx.head, fx.digests[record.revision] = record.revision, digest
	testing.expect_value(t, m.chain.observed_ms, u64(500))
	testing.expect(t, m.live.pending_at == sv.Event_Time{true, 600})
	clock_agrees(t, fx)
}

// A record that wins over the armed Complete keeps the engine and the ledger.
@(test)
pair_clock_displaced_pair_keeps_the_winning_record :: proc(t: ^testing.T) {
	fx := clock_start(t)
	defer clock_free(fx)
	m := fx.pg.s.mon
	m.live.pending_at = {true, 500}
	clock_complete(t, fx)
	engine, image, charged := m.chain.engine, m.chain.image, m.chain.charged
	record := clock_record(fx, 170)
	record.event = {op = .Stop}
	clock_append(t, fx, record)
	testing.expect(t, !m.attach.active && !m.pending_paired)
	testing.expect(t, m.chain.engine == engine && m.chain.image == image && m.chain.charged == charged)
	testing.expect_value(t, m.chain.observed_ms, u64(500))
	clock_agrees(t, fx)
}

@(test)
pair_clock_time_above_the_bound_writes_no_entry :: proc(t: ^testing.T) {
	fx := clock_start(t)
	defer clock_free(fx)
	s := &fx.pg.s
	m := s.mon
	before := m.chain
	m.live.pending_at = {true, st.EVIDENCE_TIME_MAX + 1}
	clock_complete(t, fx)
	record := clock_record(fx, 170)
	testing.expect_value(t, progress_pre_append(s, {now_ms = 170}, record), st.Reason.Invalid)
	testing.expect(t, !m.has_pending && m.chain == before)

	digest, ok := st.record_digest(s.stamp.digest, record)
	testing.expect(t, ok)
	nbuf: [PROGRESS_NAME_BYTES]u8
	exists, uncertain := entry_exists(s.host_fd, progress_evidence_name(&nbuf, record.revision, digest))
	testing.expect(t, !exists && !uncertain)
	clock_agrees(t, fx)
}
