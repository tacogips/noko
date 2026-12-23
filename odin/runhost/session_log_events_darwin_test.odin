#+test
#+build darwin
package runhost

// The event companion codec, the recording boundary and the joins of the logs
// reader over a real private host directory. The CLI acceptance records the
// same files through the production run path.

import rp "../runprogress"
import rs "../runstate"
import sr "../sessionreport"
import st "../runstore"
import "core:sys/posix"
import "core:testing"

@(private = "file")
events_bind :: proc(fx: ^Pg_Fixture) {
	m := fx.s.mon
	m.live = Live {
		active = true,
		bound = rp.Bound{live = true, dispatched = true, started = true, generation = 5, key = fx.key},
	}
	m.live.env.key = fx.key
	ring_reset(&m.ring, 5, fx.key)
}

@(private = "file")
events_start :: proc(t: ^testing.T) -> ^Pg_Fixture {
	fx := pg_new(t)
	pg_arm(t, fx)
	fx.s.stamp = {identity = fx.header.identity, revision = 1, digest = pg_digest(1)}
	events_bind(fx)
	return fx
}

@(private = "file")
events_recent :: proc(classes: ..sr.Event_Class) -> (r: sr.Recent) {
	for c in classes {sr.recent_push(&r, c)}
	return
}

// Recompute the checksum so that only the semantic check can refuse.
@(private = "file")
events_resealed :: proc(bytes: [EVENTS_BYTES]u8, at: int, value: u8) -> (out: [EVENTS_BYTES]u8) {
	out = bytes
	out[at] = value
	sum := sha256(out[:EVENTS_BODY])
	copy(out[EVENTS_BODY:], sum[:])
	return
}

@(test)
report_events_companion_rejects_damage :: proc(t: ^testing.T) {
	record := Events_Record {
		revision = 9, journal = pg_digest(3), evidence = pg_digest(4),
		batch = {key = test_key(1), last = 7, recent = events_recent(.Output, .Output, .Warning)},
	}
	bytes := events_encode(record)
	got, ok := events_decode(bytes[:])
	testing.expect(t, ok && got == record)
	testing.expect_value(t, EVENTS_BYTES, 252)
	for i in 0 ..< EVENTS_BYTES {
		bad := bytes
		bad[i] ~= 1
		_, accepted := events_decode(bad[:])
		testing.expectf(t, !accepted, "flip at %d", i)
	}
	_, short := events_decode(bytes[:EVENTS_BYTES - 1])
	testing.expect(t, !short)
	longer: [EVENTS_BYTES + 1]u8
	copy(longer[:], bytes[:])
	_, long := events_decode(longer[:])
	testing.expect(t, !long)

	// Version, reserved, last below count, count 0 and 21, unknown tags and
	// nonzero slack.
	rows := [?]struct {at: int, value: u8}{
		{8, 2}, {10, 1}, {188, 2}, {196, 0}, {196, 21}, {200, 0}, {200, 6}, {203, 1}, {219, 1},
	}
	for row in rows {
		bad := events_resealed(bytes, row.at, row.value)
		_, accepted := events_decode(bad[:])
		testing.expectf(t, !accepted, "byte %d set to %d", row.at, row.value)
	}
}

@(test)
report_events_replacement_keeps_the_old_key :: proc(t: ^testing.T) {
	fx := events_start(t)
	defer pg_free(fx)
	m := fx.s.mon
	m.live.pending_events, m.live.pending_seq = events_recent(.Other), 1
	fresh := fx.key
	fresh.attempt += 1

	// A record of another attempt never takes the pending classes.
	other := st.Evidence{key = fresh, digest = pg_digest(20)}
	progress_freeze_events(m, rs.Record{event = {op = .Progress, key = fresh}}, &other)
	testing.expect(t, !other.logged)

	// The replacement record names the old key and its entry the fresh one.
	entry := st.Evidence{key = fresh, digest = pg_digest(21)}
	progress_freeze_events(m, rs.Record{event = {op = .Replace_Reserve, key = fx.key}}, &entry)
	testing.expect(t, entry.logged && m.events.key == fx.key && m.events.last == 1)

	// Before Dispatch there is no owner.
	m.live.bound.dispatched = false
	early := st.Evidence{key = fx.key, digest = pg_digest(22)}
	progress_freeze_events(m, rs.Record{event = {op = .Progress, key = fx.key}}, &early)
	testing.expect(t, !early.logged)
}

@(test)
report_events_writer_freezes_consumes_and_joins :: proc(t: ^testing.T) {
	fx := events_start(t)
	defer pg_free(fx)
	m := fx.s.mon
	digests: [st.MONITOR_MAX_REVISION + 1]st.Digest
	digests[1] = pg_digest(1)
	pg_append(t, fx, pg_reserve_record(fx), &digests[2])

	classes := [?]sr.Event_Class{.Output, .Snapshot, .Warning, .Usage, .Other}
	sinks := [?]rp.Kind{.Output, .Snapshot, .Warning, .Usage, .Other}
	sent: [26]sr.Event_Class
	for i in 0 ..< 25 {
		sent[i] = classes[(i + i / 5) % len(classes)]
		testing.expect(t, ring_push(&m.ring, {kind = sinks[(i + i / 5) % len(sinks)], generation = 5, key = fx.key, seq = u64(i + 1), text_len = 1}))
	}
	mon_drain(&fx.s, 1)
	testing.expect_value(t, m.live.pending_seq, u64(25))

	// The published batch is frozen. A retry after a newer callback writes the
	// same bytes, and only the frozen part is consumed.
	poll := pg_poll_record(fx, 3)
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = poll.now_ms}, poll), st.Reason.None)
	sent[25] = .Warning
	testing.expect(t, ring_push(&m.ring, {kind = .Warning, generation = 5, key = fx.key, seq = 26}))
	// A stale generation and a foreign attempt add no class and use no sequence.
	stranger := fx.key
	stranger.attempt += 1
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 4, key = fx.key, seq = 27, text_len = 1}))
	testing.expect(t, ring_push(&m.ring, {kind = .Snapshot, generation = 5, key = stranger, seq = 27}))
	mon_drain(&fx.s, 2)
	testing.expect_value(t, progress_pre_append(&fx.s, {now_ms = poll.now_ms}, poll), st.Reason.None)
	pg_append(t, fx, poll, &digests[3])
	testing.expect(t, m.live.pending_events == events_recent(.Warning))

	// A damaged batch adds nothing.
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = fx.key, seq = 27, text_len = 1}))
	testing.expect(t, ring_push(&m.ring, {kind = .Output, generation = 5, key = fx.key, seq = 27, text_len = 1}))
	mon_drain(&fx.s, 3)
	pg_append(t, fx, pg_poll_record(fx, 4), &digests[4])
	testing.expect_value(t, m.live.pending_events.n, 0)
	pg_append(t, fx, pg_poll_record(fx, 5), &digests[5])

	want: sr.Recent
	for c in sent {sr.recent_push(&want, c)}

	progress_release(&fx.s)
	testing.expect_value(t, progress_open(&fx.s, fx.binding[:], fx.field), st.Reason.None)
	j := new(Events_Join)
	defer free(j)
	// The fixture reserves without a Dispatch record, so the join table names
	// revision two as the dispatch of the key.
	join :: proc(fx: ^Pg_Fixture, j: ^Events_Join, digests: []st.Digest, ops: [4]rs.Operation) -> st.Reason {
		j^ = {}
		for op, i in ops {j.ops[i + 2], j.keys[i + 2] = op, fx.key}
		return progress_load_chain(fx.s.host_fd, fx.s.device, fx.s.mon, digests, 5, nil, j)
	}
	testing.expect_value(t, join(fx, j, digests[:], {.Dispatch, .Poll, .Poll, .Poll}), st.Reason.None)
	testing.expect(t, j.n == 1 && j.attempts[0].last == 26 && j.attempts[0].recent == want)
	// No dispatch, a batch after completion and another attempt are refused.
	testing.expect_value(t, join(fx, j, digests[:], {.Poll, .Poll, .Poll, .Poll}), st.Reason.Corrupt)
	testing.expect_value(t, join(fx, j, digests[:], {.Dispatch, .Complete, .Poll, .Poll}), st.Reason.Corrupt)
	testing.expect_value(t, join(fx, j, digests[:], {.Dispatch, .Poll, .Poll, .Poll}), st.Reason.None)
	j^ = {}
	for i in 2 ..= 5 {j.ops[i], j.keys[i] = .Poll, fx.key}
	j.ops[2], j.ops[3] = .Dispatch, .Replace_Reserve
	j.keys[3].attempt += 1
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, fx.s.mon, digests[:], 5, nil, j), st.Reason.Identity_Mismatch)

	// The committed version requires its companion, also below the head.
	nbuf: [PROGRESS_NAME_BYTES]u8
	ebytes: [st.EVIDENCE_TIMED_BYTES]u8
	n, r := read_private_file(fx.s.host_fd, progress_evidence_name(&nbuf, 3, digests[3]), ebytes[:], 0, fx.s.device)
	testing.expect_value(t, r, st.Reason.None)
	entry, commit, ok := st.evidence_decode(ebytes[:n])
	testing.expect(t, ok && entry.logged)

	// A loose file that no entry selects is never read.
	testing.expect_value(t, join(fx, j, digests[:], {.Dispatch, .Poll, .Poll, .Poll}), st.Reason.None)
	selected := j.commits
	debris := [1]u8{0}
	testing.expect_value(t, write_immutable(fx.s.host_fd, events_name(&nbuf, pg_digest(99)), debris[:], fx.s.device), st.Reason.None)
	testing.expect_value(t, join(fx, j, digests[:], {.Dispatch, .Poll, .Poll, .Poll}), st.Reason.None)
	testing.expect(t, j.commits == selected)

	// A valid rewrite of one companion keeps the chain but changes the
	// companion commitments that the confirmation pass compares.
	companion: [EVENTS_BYTES]u8
	size, cr := read_private_file(fx.s.host_fd, events_name(&nbuf, commit), companion[:], EVENTS_BYTES, fx.s.device)
	testing.expect(t, cr == .None && size == EVENTS_BYTES)
	forged := events_resealed(companion, 200, companion[200] % u8(max(sr.Event_Class)) + 1)
	fbuf, fnamed := name_buffer(events_name(&nbuf, commit))
	testing.expect(t, fnamed && posix.unlinkat(posix.FD(fx.s.host_fd), cname_of(&fbuf), {}) == .OK)
	testing.expect_value(t, write_immutable(fx.s.host_fd, events_name(&nbuf, commit), forged[:], fx.s.device), st.Reason.None)
	testing.expect_value(t, join(fx, j, digests[:], {.Dispatch, .Poll, .Poll, .Poll}), st.Reason.None)
	testing.expect(t, j.commits != selected)

	cbuf, named := name_buffer(events_name(&nbuf, commit))
	testing.expect(t, named && posix.unlinkat(posix.FD(fx.s.host_fd), cname_of(&cbuf), {}) == .OK)
	testing.expect_value(t, join(fx, j, digests[:], {.Dispatch, .Poll, .Poll, .Poll}), st.Reason.Incomplete)
	// Readers that do not ask for events never open companions.
	testing.expect_value(t, progress_load_chain(fx.s.host_fd, fx.s.device, fx.s.mon, digests[:], 5), st.Reason.None)
}
