#+test
package runstore

import "core:testing"
import rs "../runstate"

@(private)
mon_digest :: proc(first: u8) -> Digest {
	d: Digest
	d[0] = first
	return d
}

@(private)
mon_header :: proc() -> rs.Header {
	h := rs.Header{identity = {run_id = 7}, limit = 6, start_ms = 100, deadline_ms = 600000, stall_ms = 5000}
	h.identity.definition[0] = 1
	h.identity.policy[0] = 2
	return h
}

@(private)
mon_policy :: proc() -> Monitor_Policy {
	return {
		policy = mon_digest(9), grant = mon_digest(8), check_ms = 5000, stall_ms = 5000, grace_ms = 90000,
		max_replacements = 2, max_revision = 16,
	}
}

@(private)
mon_key :: proc(h: rs.Header, attempt: u64) -> rs.Key {
	return {identity = h.identity, ticket = {run_id = h.identity.run_id, serial = 1}, attempt = attempt}
}

@(private)
mon_entry :: proc(h: rs.Header, c: Chain, revision: u64) -> Evidence {
	e := Evidence{
		revision = revision, digest = mon_digest(u8(revision)), previous = c.commit, key = mon_key(h, 1),
		engine_before = c.engine, engine_after = c.engine, engine_head = c.engine_head,
		image_size = 64, image = c.image, sample_ms = 100 + revision,
	}
	if c.engine == 0 {
		e.engine_after = 1
		e.engine_head = revision - 1
		e.image = mon_digest(0x40)
	}
	return e
}

@(test)
monitor_manifest_roundtrip_and_damage :: proc(t: ^testing.T) {
	h := mon_header()
	m, ok := monitor_manifest(h, mon_policy())
	testing.expect(t, ok && m.max_attempts == 3 && m.root_limit == 6 && m.stall_ms == 5000)
	bytes := monitor_encode(m)
	got, commit, valid := monitor_decode(bytes[:])
	testing.expect(t, valid && got == m && monitor_valid(got, h))
	for i in 0 ..< len(bytes) {
		bad := bytes
		bad[i] ~= 1
		_, _, accepted := monitor_decode(bad[:])
		testing.expect(t, !accepted)
	}
	_, _, short := monitor_decode(bytes[:len(bytes) - 1])
	testing.expect(t, !short)
	testing.expect(t, commit == mon_digest_of_tail(bytes[:]))
}

@(private)
mon_digest_of_tail :: proc(bytes: []u8) -> Digest {
	d: Digest
	copy(d[:], bytes[MONITOR_MANIFEST_BODY:])
	return d
}

@(test)
monitor_manifest_rejects_zero_and_mismatched_bounds :: proc(t: ^testing.T) {
	h := mon_header()
	p := mon_policy()
	cases: [8]Monitor_Policy
	for i in 0 ..< len(cases) {cases[i] = p}
	cases[0].stall_ms = 0
	cases[1].check_ms = 0
	cases[2].grace_ms = 0
	cases[3].max_revision = 0
	cases[4].max_revision = MONITOR_MAX_REVISION + 1
	cases[5].max_replacements = MONITOR_MAX_REPLACEMENTS + 1
	cases[6].stall_ms = 4000 // disagrees with the header
	cases[7].check_ms = 6000 // later than the stall window
	for c in cases {
		_, ok := monitor_manifest(h, c)
		testing.expect(t, !ok)
	}
	zero := p
	zero.policy = {}
	_, ok := monitor_manifest(h, zero)
	testing.expect(t, !ok)
	// A manifest sealed for another header never validates.
	m, mok := monitor_manifest(h, p)
	testing.expect(t, mok)
	other := h
	other.limit = 5
	testing.expect(t, !monitor_valid(m, other))
	other = h
	other.identity.policy[1] = 1
	testing.expect(t, !monitor_valid(m, other))
	// A header with no stall window cannot be monitored.
	legacy := h
	legacy.stall_ms = 0
	_, ok = monitor_manifest(legacy, p)
	testing.expect(t, !ok)
}

@(test)
evidence_roundtrip_and_damage :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	e := mon_entry(h, c, 2)
	bytes, commit := evidence_encode(e)
	got, gcommit, ok := evidence_decode(bytes[:])
	testing.expect(t, ok && got == e && gcommit == commit)
	for i in 0 ..< len(bytes) {
		bad := bytes
		bad[i] ~= 1
		_, _, accepted := evidence_decode(bad[:])
		testing.expect(t, !accepted)
	}
	// Context-free bounds are enforced at decode.
	zero := e
	zero.image_size = 0
	zb, _ := evidence_encode(zero)
	_, _, ok = evidence_decode(zb[:])
	testing.expect(t, !ok)
	big := e
	big.image_size = MONITOR_IMAGE_MAX + 1
	bb, _ := evidence_encode(big)
	_, _, ok = evidence_decode(bb[:])
	testing.expect(t, !ok)
	future := e
	future.engine_head = future.revision
	fb, _ := evidence_encode(future)
	_, _, ok = evidence_decode(fb[:])
	testing.expect(t, !ok)
}

@(test)
chain_accepts_contiguous_entries_and_finishes_at_head :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	testing.expect_value(t, chain_finish(c, 1), Chain_Reason.None)
	testing.expect_value(t, chain_finish(c, 2), Chain_Reason.Interrupted)
	for rev in u64(2) ..= 5 {
		e := mon_entry(h, c, rev)
		_, commit := evidence_encode(e)
		testing.expect_value(t, chain_accept(&c, e, commit, e.digest), Chain_Reason.None)
	}
	testing.expect(t, c.revision == 5 && c.engine == 1 && c.count == 4)
	testing.expect_value(t, chain_finish(c, 5), Chain_Reason.None)
	testing.expect_value(t, chain_finish(c, 6), Chain_Reason.Interrupted)
}

@(test)
chain_rejects_replacement_gap_stale_link_and_bounds :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	first := mon_entry(h, c, 2)
	_, commit := evidence_encode(first)
	testing.expect_value(t, chain_accept(&c, first, commit, first.digest), Chain_Reason.None)

	// A different record at the revision replaces the journal digest.
	e := mon_entry(h, c, 3)
	testing.expect_value(t, chain_check(c, e, mon_digest(99)), Chain_Reason.Replaced)
	// A gap and a repeated revision are both stale publications.
	gap := mon_entry(h, c, 4)
	testing.expect_value(t, chain_check(c, gap, gap.digest), Chain_Reason.Gap)
	again := first
	testing.expect_value(t, chain_check(c, again, again.digest), Chain_Reason.Gap)
	// The previous commitment must be the chain head.
	link := e
	link.previous = mon_digest(77)
	testing.expect_value(t, chain_check(c, link, link.digest), Chain_Reason.Link)
	// Foreign identity and attempt bounds.
	key := e
	key.key.identity.run_id = 8
	testing.expect_value(t, chain_check(c, key, key.digest), Chain_Reason.Key)
	key = e
	key.key.attempt = 0
	testing.expect_value(t, chain_check(c, key, key.digest), Chain_Reason.Key)
	key = e
	key.key.attempt = u64(m.root_limit) + u64(m.max_replacements) + 1
	testing.expect_value(t, chain_check(c, key, key.digest), Chain_Reason.Key)
	key.key.attempt = u64(m.root_limit) + u64(m.max_replacements)
	testing.expect_value(t, chain_check(c, key, key.digest), Chain_Reason.None)
	// A host-only entry may not alter the engine image or head.
	img := e
	img.image = mon_digest(0x41)
	testing.expect_value(t, chain_check(c, img, img.digest), Chain_Reason.Engine)
	head := e
	head.engine_head = 0
	testing.expect_value(t, chain_check(c, head, head.digest), Chain_Reason.Engine)
	// Engine revisions never jump or move back.
	jump := e
	jump.engine_after = c.engine + 2
	testing.expect_value(t, chain_check(c, jump, jump.digest), Chain_Reason.Engine)
	stale := e
	stale.engine_before = 0
	testing.expect_value(t, chain_check(c, stale, stale.digest), Chain_Reason.Engine)
	// The charge never exceeds the root limit and never wraps.
	over := e
	over.charge = m.root_limit + 1
	testing.expect_value(t, chain_check(c, over, over.digest), Chain_Reason.Charge)
	wrap := e
	wrap.charge = max(u32)
	testing.expect_value(t, chain_check(c, wrap, wrap.digest), Chain_Reason.Charge)
	// The sealed revision bound is a hard stop.
	late := c
	late.revision = u64(m.max_revision)
	next := mon_entry(h, late, u64(m.max_revision) + 1)
	testing.expect_value(t, chain_check(late, next, next.digest), Chain_Reason.Bound)
	testing.expect(t, chain_admits(c, 0) && chain_admits(c, 13) && !chain_admits(c, 14) && !chain_admits(late, 0))
	// The valid entry still passes after every rejection above.
	testing.expect_value(t, chain_check(c, e, e.digest), Chain_Reason.None)
}

@(test)
chain_engine_change_advances_by_one_with_new_head :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	first := mon_entry(h, c, 2)
	_, commit := evidence_encode(first)
	testing.expect_value(t, chain_accept(&c, first, commit, first.digest), Chain_Reason.None)
	changed := mon_entry(h, c, 3)
	changed.engine_after = 2
	changed.engine_head = 2
	changed.image = mon_digest(0x42)
	changed.charge = 1
	_, commit = evidence_encode(changed)
	testing.expect_value(t, chain_accept(&c, changed, commit, changed.digest), Chain_Reason.None)
	testing.expect(t, c.engine == 2 && c.engine_head == 2 && c.charged == 1 && c.image == changed.image)
	// An unchanged engine must now carry the new image forward.
	host := mon_entry(h, c, 4)
	testing.expect_value(t, chain_check(c, host, host.digest), Chain_Reason.None)
	host.image = first.image
	testing.expect_value(t, chain_check(c, host, host.digest), Chain_Reason.Engine)
}

@(test)
record_digest_matches_frame_chain :: proc(t: ^testing.T) {
	h := mon_header()
	record := rs.Record{identity = h.identity, expected = 1, revision = 2, now_ms = 150, event = {op = .Poll}}
	prev := mon_digest(5)
	d, ok := record_digest(prev, record)
	testing.expect(t, ok)
	body := write_record_body(record)
	frame, want, fok := encode_frame_envelope(body[:], prev)
	testing.expect(t, fok && d == want)
	checked, vok := verify_frame_envelope(frame[:], prev)
	testing.expect(t, vok && checked == d)
	record.now_ms += 1
	other, _ := record_digest(prev, record)
	testing.expect(t, other != d)
}

@(test)
chain_allows_entries_before_the_first_reservation :: proc(t: ^testing.T) {
	h := mon_header()
	m, _ := monitor_manifest(h, mon_policy())
	c := chain_start(m, mon_digest(3))
	// A cancel before any reservation has no engine, image or key.
	pre := Evidence{revision = 2, digest = mon_digest(2), previous = c.commit, sample_ms = 101}
	bytes, commit := evidence_encode(pre)
	got, _, ok := evidence_decode(bytes[:])
	testing.expect(t, ok && got == pre)
	testing.expect_value(t, chain_accept(&c, pre, commit, pre.digest), Chain_Reason.None)
	testing.expect(t, c.engine == 0 && c.count == 1)
	// The same shape with an image or a key is not a pre-engine entry.
	bad := Evidence{revision = 3, digest = mon_digest(3), previous = c.commit, image_size = 8, image = mon_digest(1)}
	bb, _ := evidence_encode(bad)
	_, _, ok = evidence_decode(bb[:])
	testing.expect(t, !ok)
	keyed := Evidence{revision = 3, digest = mon_digest(3), previous = c.commit, key = mon_key(h, 1)}
	testing.expect_value(t, chain_check(c, keyed, keyed.digest), Chain_Reason.Key)
	// The first reservation can still initialise the engine afterwards.
	first := mon_entry(h, c, 3)
	testing.expect_value(t, chain_check(c, first, first.digest), Chain_Reason.None)
	// An engine cannot disappear once it exists.
	_, commit = evidence_encode(first)
	testing.expect_value(t, chain_accept(&c, first, commit, first.digest), Chain_Reason.None)
	gone := Evidence{revision = 4, digest = mon_digest(4), previous = c.commit}
	testing.expect_value(t, chain_check(c, gone, gone.digest), Chain_Reason.Engine)
}
