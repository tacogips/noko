#+test
package runstore

import "core:testing"
import rs "../runstate"
import fc "../flowcore"

@(private = "file")
rep_record :: proc(h: rs.Header, revision: u64, old, fresh: rs.Key) -> rs.Record {
	r := rs.Record{identity = h.identity, expected = revision - 1, revision = revision, now_ms = 100 + revision}
	r.event = {op = .Replace_Reserve, key = old}
	r.issued[0] = fresh
	r.issued_count = 1
	return r
}

// The entry that owns `record`, one engine step past the chain engine.
@(private = "file")
rep_entry :: proc(h: rs.Header, c: Chain, record: rs.Record) -> Evidence {
	e := mon_entry(h, c, record.revision)
	e.key = record.issued[0]
	e.decision = DECISION_REPLACE
	e.charge = 1
	e.engine_after = c.engine + 1
	e.engine_head = record.revision - 1
	e.image = mon_digest(0x50 + u8(c.engine))
	e.image_size = 64
	return e
}

// A chain holding the first reservation entry with attempt one.
@(private = "file")
rep_chain :: proc(h: rs.Header) -> (c: Chain, m: Monitor_Manifest) {
	m, _ = monitor_manifest(h, mon_policy())
	c = chain_start(m, mon_digest(3))
	first := mon_entry(h, c, 2)
	_, commit := evidence_encode(first)
	chain_accept(&c, first, commit, first.digest)
	return
}

@(private = "file")
rep_accept :: proc(c: ^Chain, e: Evidence, record: rs.Record) -> Chain_Reason {
	_, commit := evidence_encode(e)
	return chain_accept_replace(c, e, commit, e.digest, record, 8)
}

@(test)
monitored_header_codec_is_versioned_and_sealed :: proc(t: ^testing.T) {
	legacy := mon_header()
	monitored := legacy
	monitored.monitored = true
	lbytes, lok := encode_header(legacy)
	mbytes, mok := encode_header(monitored)
	testing.expect(t, lok && mok)
	testing.expect_value(t, get_le(lbytes[8:10]), u64(1))
	testing.expect_value(t, get_le(mbytes[8:10]), u64(HEADER_VERSION_MONITORED))
	// The mode is part of the header commitment.
	lc, _ := header_commitment(legacy)
	mc, _ := header_commitment(monitored)
	testing.expect(t, lc != mc)
	got, ok := decode_header(mbytes[:])
	testing.expect(t, ok && got == monitored && got.monitored)
	got, ok = decode_header(lbytes[:])
	testing.expect(t, ok && got == legacy && !got.monitored)
	// A flipped version byte breaks the header digest and an unknown version fails.
	flip := lbytes
	flip[8] = HEADER_VERSION_MONITORED
	_, ok = decode_header(flip[:])
	testing.expect(t, !ok)
	unknown := mbytes
	unknown[8] = 3
	_, ok = decode_header(unknown[:])
	testing.expect(t, !ok)
	// A monitored header without a stall window is never written.
	bad := monitored
	bad.stall_ms = 0
	_, ok = encode_header(bad)
	testing.expect(t, !ok)
}

@(test)
replace_record_roundtrips_and_needs_monitored_header :: proc(t: ^testing.T) {
	h := mon_header()
	h.monitored = true
	record := rep_record(h, 4, mon_key(h, 1), mon_key(h, 2))
	body := write_record_body(record)
	got, ok := read_record_body(body[:])
	testing.expect(t, ok && got == record)
	testing.expect(t, canonical_record_slots(record, h, 4))
	legacy := h
	legacy.monitored = false
	testing.expect(t, !canonical_record_slots(record, legacy, 4))
	// One issued key of the same ticket and a strictly higher attempt.
	same := record
	same.issued[0].attempt = 1
	testing.expect(t, !canonical_record_slots(same, h, 4))
	other := record
	other.issued[0].ticket.serial = 2
	testing.expect(t, !canonical_record_slots(other, h, 4))
	none := record
	none.issued_count = 0
	none.issued[0] = {}
	testing.expect(t, !canonical_record_slots(none, h, 4))
	zero := record
	zero.event.key = {}
	testing.expect(t, !canonical_record_slots(zero, h, 4))
	// A tag past the new operation is not a record.
	body[96] = u8(rs.Operation.Replace_Reserve) + 1
	_, ok = read_record_body(body[:])
	testing.expect(t, !ok)
}

@(test)
replace_chain_accepts_one_fresh_attempt_and_counts_it :: proc(t: ^testing.T) {
	h := mon_header()
	h.monitored = true
	c, m := rep_chain(h)
	record := rep_record(h, 3, mon_key(h, 1), mon_key(h, 2))
	e := rep_entry(h, c, record)
	bytes, commit := evidence_encode(e)
	back, bcommit, ok := evidence_decode(bytes[:])
	testing.expect(t, ok && back == e && bcommit == commit)
	testing.expect_value(t, rep_accept(&c, e, record), Chain_Reason.None)
	testing.expect(t, c.replaced == 1 && c.attempt == 2 && c.charged == 1 && c.engine == 2 && c.revision == 3)
	testing.expect_value(t, c.manifest.max_replacements, m.max_replacements)
	// The same entry again is stale and the same attempt is a duplicate.
	testing.expect_value(t, rep_accept(&c, e, record), Chain_Reason.Replace_Shape)
	dup := rep_record(h, 4, mon_key(h, 2), mon_key(h, 2))
	testing.expect_value(t, chain_check_replace(c, rep_entry(h, c, dup), mon_digest(4), dup, 8), Chain_Reason.Replace_Shape)
	back_attempt := rep_record(h, 4, mon_key(h, 1), mon_key(h, 2))
	testing.expect_value(t, chain_check_replace(c, rep_entry(h, c, back_attempt), mon_digest(4), back_attempt, 8), Chain_Reason.Replace_Shape)
}

@(test)
replace_entry_never_passes_the_plain_chain :: proc(t: ^testing.T) {
	h := mon_header()
	h.monitored = true
	c, _ := rep_chain(h)
	record := rep_record(h, 3, mon_key(h, 1), mon_key(h, 2))
	e := rep_entry(h, c, record)
	// A replacement decision cannot ride a host-only publication.
	testing.expect_value(t, chain_check(c, e, e.digest), Chain_Reason.Replace_Shape)
	_, commit := evidence_encode(e)
	testing.expect_value(t, chain_accept(&c, e, commit, e.digest), Chain_Reason.Replace_Shape)
	testing.expect(t, c.revision == 2 && c.replaced == 0)
	// A replacement record with a plain entry is refused as well.
	plain := mon_entry(h, c, 3)
	testing.expect_value(t, chain_check_replace(c, plain, plain.digest, record, 8), Chain_Reason.Replace_Shape)
	other := record
	other.event.op = .Reserve
	testing.expect_value(t, chain_check_replace(c, e, e.digest, other, 8), Chain_Reason.Replace_Shape)
}

@(test)
replace_chain_binds_charge_engine_key_and_record :: proc(t: ^testing.T) {
	h := mon_header()
	h.monitored = true
	c, _ := rep_chain(h)
	record := rep_record(h, 3, mon_key(h, 1), mon_key(h, 2))
	good := rep_entry(h, c, record)
	testing.expect_value(t, chain_check_replace(c, good, good.digest, record, 8), Chain_Reason.None)

	e := good
	e.charge = 0
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, 8), Chain_Reason.Replace_Shape)
	e.charge = 2
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, 8), Chain_Reason.Replace_Shape)
	e = good
	e.engine_after = c.engine
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, 8), Chain_Reason.Replace_Shape)
	e = good
	e.key = mon_key(h, 3)
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, 8), Chain_Reason.Replace_Shape)
	e = good
	e.revision = 4
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, 8), Chain_Reason.Replace_Shape)
	// The common chain checks still apply after the joint shape.
	e = good
	testing.expect_value(t, chain_check_replace(c, e, mon_digest(99), record, 8), Chain_Reason.Replaced)
	e.previous = mon_digest(77)
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, 8), Chain_Reason.Link)
	spent := c
	spent.charged = u64(c.manifest.root_limit)
	testing.expect_value(t, chain_check_replace(spent, good, good.digest, record, 8), Chain_Reason.Charge)
}

@(test)
replace_chain_enforces_cap_and_settlement_reserve :: proc(t: ^testing.T) {
	h := mon_header()
	h.monitored = true
	c, m := rep_chain(h)
	// The settlement reserve keeps revisions free beyond the next record.
	record := rep_record(h, 3, mon_key(h, 1), mon_key(h, 2))
	e := rep_entry(h, c, record)
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, u32(m.max_revision) - 3), Chain_Reason.None)
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, u32(m.max_revision) - 2), Chain_Reason.Reserve)
	testing.expect_value(t, chain_check_replace(c, e, e.digest, record, 14), Chain_Reason.Reserve)

	// The sealed replacement cap is two.
	for i in 0 ..< m.max_replacements {
		rev := 3 + u64(i)
		rec := rep_record(h, rev, mon_key(h, u64(i) + 1), mon_key(h, u64(i) + 2))
		testing.expect_value(t, rep_accept(&c, rep_entry(h, c, rec), rec), Chain_Reason.None)
	}
	rev := 3 + u64(m.max_replacements)
	rec := rep_record(h, rev, mon_key(h, u64(m.max_replacements) + 1), mon_key(h, u64(m.max_replacements) + 2))
	testing.expect_value(t, chain_check_replace(c, rep_entry(h, c, rec), mon_digest(1), rec, 8), Chain_Reason.Replacements)
	testing.expect(t, c.replaced == m.max_replacements)
}

// Pure replay stores no digest, so time corruption must be caught by the sealed
// record. Every single-byte change of now_ms, including a +1, keeps the
// original identity, revision and previous digest and must be refused before
// any record body is read.
@(test)
sealed_record_rejects_single_byte_time_corruption :: proc(t: ^testing.T) {
	h := mon_header()
	h.monitored = true
	record := rep_record(h, 4, mon_key(h, 1), mon_key(h, 2))
	prev := mon_digest(9)
	body := write_record_body(record)
	frame, sealed, ok := encode_frame_envelope(body[:], prev)
	testing.expect(t, ok)
	checked, vok := verify_frame_envelope(frame[:], prev)
	testing.expect(t, vok && checked == sealed)

	time_at :: 14 + 88
	plus := frame
	put_le(plus[time_at:time_at + 8], record.now_ms + 1)
	testing.expect(t, plus != frame)
	got, accepted := verify_frame_envelope(plus[:], prev)
	testing.expect(t, !accepted && got == Digest{})

	for i in 0 ..< 8 {
		for delta in ([2]u8{1, 0x80}) {
			bad := frame
			bad[time_at + i] ~= delta
			got, accepted = verify_frame_envelope(bad[:], prev)
			testing.expectf(t, !accepted && got == Digest{}, "time byte %d delta %x", i, delta)
		}
	}
	// Rejection leaves the sealed frame usable, and another chain position refuses it.
	again, aok := verify_frame_envelope(frame[:], prev)
	testing.expect(t, aok && again == sealed)
	_, wrong := verify_frame_envelope(frame[:], mon_digest(10))
	testing.expect(t, !wrong)
}

// The same corruption against a real sealed monitored image ending in a
// Replace_Reserve frame. The original seal digest is kept, so the image must be
// refused before any workspace is published, and the digest of a damaged record
// must not satisfy the sealed chain entry.
@(test)
sealed_image_rejects_time_corruption_without_applying :: proc(t: ^testing.T) {
	json := `{"format":"noko-local-v1","id":"test","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"}],"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if plan == nil {return}
	defer fc.plan_release(&plan)
	h := rs.Header{identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = 1, deadline_ms = 100000, stall_ms = 10, monitored = true}
	a, b := new(rs.Workspace), new(rs.Workspace)
	defer free(a); defer free(b)
	testing.expect(t, rs.create(a, plan, h))
	reserve := rs.prepare(a, plan, h.identity, 1, {now_ms = 1}, {event = {op = .Reserve}}, b)
	testing.expect_value(t, reserve.status, rs.Status.Prepared)
	if reserve.status != .Prepared {return}
	old := reserve.record.issued[0]
	dispatch := rs.prepare(b, plan, h.identity, 2, {now_ms = 2}, {event = {op = .Dispatch, key = old}}, a)
	testing.expect_value(t, dispatch.status, rs.Status.Prepared)
	if dispatch.status != .Prepared {return}
	replace := rs.prepare(a, plan, h.identity, 3, {now_ms = 500}, {event = {op = .Replace_Reserve, key = old}}, b)
	testing.expect_value(t, replace.status, rs.Status.Prepared)
	if replace.status != .Prepared {return}

	header, hok := encode_header(h)
	testing.expect(t, hok)
	prior: Digest
	copy(prior[:], header[112:])
	records := [3]rs.Record{reserve.record, dispatch.record, replace.record}
	image: [HEADER_BYTES + 3*FRAME_BYTES + SEAL_BYTES]u8
	copy(image[:HEADER_BYTES], header[:])
	digests: [3]Digest
	for rec, i in records {
		body := write_record_body(rec)
		frame, digest, fok := encode_frame_envelope(body[:], prior)
		testing.expect(t, fok)
		copy(image[HEADER_BYTES + i*FRAME_BYTES:], frame[:])
		digests[i] = digest
		prior = digest
	}
	seal, sok := encode_seal(4, digests[2])
	testing.expect(t, sok)
	copy(image[HEADER_BYTES + 3*FRAME_BYTES:], seal[:])
	head, summary, reason := replay_image(image[:], h, plan, 0, {}, nil, nil, a, b)
	testing.expect(t, reason == .None && head != nil && summary.revision == 4)
	if reason != .None {return}

	// A sealed chain entry for the undamaged replacement record.
	// The chain uses the monitor policy's header so its manifest is valid.
	ch := mon_header()
	ch.monitored = true
	c, _ := rep_chain(ch)
	testing.expect(t, c.revision == 2 && c.engine == 1)
	rrec := rep_record(ch, 3, mon_key(ch, 1), mon_key(ch, 2))
	entry := rep_entry(ch, c, rrec)
	rbody := write_record_body(rrec)
	_, rsealed, rok := encode_frame_envelope(rbody[:], digests[1])
	testing.expect(t, rok)
	entry.digest = rsealed
	testing.expect_value(t, chain_check_replace(c, entry, rsealed, rrec, 8), Chain_Reason.None)

	time_at := HEADER_BYTES + 2*FRAME_BYTES + 14 + 88
	for i in 0 ..< 8 {
		for delta in ([2]u8{1, 0x80}) {
			bad := image
			bad[time_at + i] ~= delta
			x, y := new(rs.Workspace), new(rs.Workspace)
			defer free(x); defer free(y)
			testing.expect(t, rs.create(x, plan, h))
			testing.expect(t, rs.create(y, plan, h))
			got, _, why := replay_image(bad[:], h, plan, 0, {}, nil, nil, x, y)
			testing.expectf(t, why == .Corrupt && got == nil, "time byte %d delta %x", i, delta)
			testing.expect(t, x.revision == 0 && y.revision == 0 && x.active_n == 0 && y.active_n == 0)

			damaged := rbody
			damaged[88 + i] ~= delta
			_, dsealed, dok := encode_frame_envelope(damaged[:], digests[1])
			testing.expect(t, dok && dsealed != rsealed)
			saved := c
			testing.expect_value(t, chain_accept_replace(&c, entry, dsealed, dsealed, rrec, 8), Chain_Reason.Replaced)
			testing.expect(t, c == saved)
		}
	}
}
