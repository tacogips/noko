#+test
package taskattempt

import "core:mem"
import "core:testing"

// Includes the boundary vectors of proofs/TaskAttempt.lean.

@(private = "file")
live :: proc(now, expiry: u64) -> Live_Facts {
	return Live_Facts{
		version = 4, expected_version = 4, revision = 2, expected_revision = 2,
		bound = true, leased = true, credential = true, running = true, now = now, expiry = expiry,
	}
}

@(test)
expiry_is_strict_and_renewal_never_shortens :: proc(t: ^testing.T) {
	testing.expect_value(t, live_decide(live(999, 1000)), Reason.None)
	testing.expect_value(t, live_decide(live(1000, 1000)), Reason.Expired)
	b := beat_decide(live(10, 1000))
	testing.expect_value(t, b.expiry, u64(300010))
	testing.expect(t, b.changed)
	long := beat_decide(live(10, 900000))
	testing.expect_value(t, long.expiry, u64(900000))
	testing.expect(t, !long.changed)
	testing.expect_value(t, beat_decide(live(max(u64) - TTL_MS + 1, max(u64))).reason, Reason.Overflow)
}

@(test)
claim_refusals_follow_the_fixed_order :: proc(t: ^testing.T) {
	good := Claim_Facts{
		version = 4, expected_version = 4, revision = 2, expected_revision = 2,
		waiting = true, source_ok = true, generation = 1, fence = 7, now = 100,
	}
	c := claim_decide(good)
	testing.expect_value(t, c.reason, Reason.None)
	testing.expect_value(t, c.generation, u64(2))
	testing.expect_value(t, c.fence, u64(8))
	testing.expect_value(t, c.expiry, u64(300100))
	f := good
	f.expected_version = 3
	f.expected_revision = 1
	testing.expect_value(t, claim_decide(f).reason, Reason.Stale_Version)
	f = good
	f.expected_revision = 1
	testing.expect_value(t, claim_decide(f).reason, Reason.Stale_Revision)
	f = good
	f.waiting = false
	testing.expect_value(t, claim_decide(f).reason, Reason.Not_Waiting)
	f = good
	f.source_ok = false
	testing.expect_value(t, claim_decide(f).reason, Reason.Bad_Source)
	f = good
	f.consumed = true
	testing.expect_value(t, claim_decide(f).reason, Reason.Consumed)
	f = good
	f.fence = max(u64)
	testing.expect_value(t, claim_decide(f).reason, Reason.Overflow)
}

@(test)
settlement_needs_evidence_and_a_retry_needs_the_same_payload :: proc(t: ^testing.T) {
	testing.expect_value(t, settle_decide(live(10, 1000), false, 8).reason, Reason.Bad_Evidence)
	s := settle_decide(live(10, 1000), true, 8)
	testing.expect_value(t, s.reason, Reason.None)
	testing.expect_value(t, s.fence, u64(9))
	r := Retry_Facts{
		version = 5, expected_version = 5, revision = 3, expected_revision = 3,
		complete = true, bound = true, credential = true, payload = true, now = 10, expiry = 1000,
	}
	testing.expect_value(t, retry_decide(r), Reason.None)
	r.payload = false
	testing.expect_value(t, retry_decide(r), Reason.Bad_Receipt)
	r.payload = true
	r.complete = false
	testing.expect_value(t, retry_decide(r), Reason.Bad_Receipt)
	r.complete = true
	r.now = 1000
	testing.expect_value(t, retry_decide(r), Reason.Expired)
}

@(test)
identifiers_and_stamps :: proc(t: ^testing.T) {
	_, empty := text_make("")
	_, spaced := text_make("a b")
	testing.expect(t, !empty && !spaced)
	out: [RFC3339_BYTES]u8
	zero, ok := rfc3339(0, &out)
	testing.expect(t, ok)
	testing.expect_value(t, zero, "1970-01-01T00:00:00.000Z")
	leap, _ := rfc3339(951782400123, &out)
	testing.expect_value(t, leap, "2000-02-29T00:00:00.123Z")
}

@(private = "file")
txt :: proc(s: string) -> Text {
	t, _ := text_make(s)
	return t
}

@(private = "file")
list :: proc(items: ..string) -> (l: List) {
	for s, i in items {l.at[i] = txt(s)}
	l.n = u8(len(items))
	return
}

@(private = "file")
rejects :: proc(t: ^testing.T, r: ^Record, e: Evidence, loc := #caller_location) {
	bad := e
	testing.expect(t, !evidence_ok(r, &bad), loc = loc)
}

// The stored forms written by hand, field by field, apart from the walker.
@(private = "file")
Expected :: struct {
	bytes: [4963]u8, // the longest record; the longest source with magic is 4108
	n:     int,
}

@(private = "file")
put :: proc(e: ^Expected, b: []u8) {
	e.n += copy(e.bytes[e.n:], b)
}

@(private = "file")
put_word :: proc(e: ^Expected, v: u64) {
	for i in 0 ..< 8 {
		one := [1]u8{u8(v >> uint(8 * i))}
		put(e, one[:])
	}
}

@(private = "file")
put_byte :: proc(e: ^Expected, v: u8) {
	one := [1]u8{v}
	put(e, one[:])
}

@(private = "file")
put_id :: proc(e: ^Expected, t: Text) {
	local := t
	put_byte(e, local.n)
	put(e, local.b[:int(local.n)])
}

@(private = "file")
put_ids :: proc(e: ^Expected, l: List) {
	put_byte(e, l.n)
	for i in 0 ..< int(l.n) {put_id(e, l.at[i])}
}

@(private = "file")
expect_body :: proc(e: ^Expected, s: Source) {
	s := s
	put_id(e, s.topic)
	put_word(e, s.task)
	put_word(e, s.revision)
	put_word(e, s.edit_version)
	put(e, s.content[:])
	put_word(e, s.device)
	put_word(e, s.inode)
	put_id(e, s.handover)
	put_id(e, s.source_attempt)
	put_id(e, s.source_session)
	put_word(e, s.generation)
	put_word(e, s.fence)
	put_word(e, s.superseded)
	put_id(e, s.workflow)
	put_id(e, s.resume_step)
	put_id(e, s.outcome)
	put_byte(e, u8(s.open_claim))
	put_byte(e, u8(s.live_lease))
	put_ids(e, s.required)
	put_ids(e, s.deliverables)
	put_ids(e, s.prior)
}

// 128 visible bytes that differ by `seed`.
@(private = "file")
longest :: proc(seed: u8) -> (t: Text) {
	t.n = MAX_ID
	for &b in t.b {b = 'a'}
	t.b[0] = 'A' + seed
	return
}

@(private = "file")
full :: proc(first: u8) -> (l: List) {
	l.n = MAX_LIST
	for i in 0 ..< MAX_LIST {l.at[i] = longest(first + u8(i))}
	return
}

// Every field at its longest; `outcome` decides whether it can be claimed.
@(private = "file")
largest :: proc(outcome: Text) -> (s: Source) {
	s = Source{
		topic = longest(0), task = max(u64), revision = 2, edit_version = 3, device = 5, inode = 6,
		handover = longest(1), source_attempt = longest(2), source_session = longest(3),
		generation = 7, fence = 9, superseded = 9, workflow = longest(4), resume_step = longest(5),
		outcome = outcome, required = full(5), deliverables = full(13), prior = full(21),
	}
	for &b, i in s.content {b = u8(i)}
	return
}

// The digest and the walked bytes of one source against the hand-written ones.
@(private = "file")
digests_as_written :: proc(t: ^testing.T, s: Source, size: int, loc := #caller_location) {
	want: Expected
	magic := "NKTAS001"
	put(&want, transmute([]u8)magic)
	expect_body(&want, s)
	testing.expect_value(t, want.n, size, loc = loc)
	testing.expect(t, source_digest(s) == sha256(want.bytes[:want.n]), "digest", loc = loc)
	out: [SOURCE_WIRE_MAX]u8
	w := Wire{writing = true, out = mem.buffer_from_slice(out[:])}
	copy_of := s
	head: [8]u8
	copy(head[:], magic)
	wire_bytes(&w, head[:])
	wire_source_body(&w, &copy_of)
	testing.expect(t, !w.bad && string(w.out[:]) == string(want.bytes[:want.n]), "bytes", loc = loc)
}

// The digest is recomputed, so the rule itself refuses and not a stale digest.
@(private = "file")
unusable :: proc(t: ^testing.T, s: Source, loc := #caller_location) {
	bad := s
	bad.digest = source_digest(bad)
	testing.expect(t, !source_valid(&bad), loc = loc)
}

@(test)
evidence_and_source_reject_each_defect :: proc(t: ^testing.T) {
	r: Record
	r.source = Source{
		topic = txt("topic:alpha"), task = 2, handover = txt("h1"), source_attempt = txt("old-attempt"),
		source_session = txt("old-session"), fence = 4, superseded = 4, workflow = txt("flow"),
		resume_step = txt("implement"), outcome = txt("reconciled"),
		required = list("implement", "check"), deliverables = list("report", "notes"), prior = list("e0"),
	}
	r.source.digest = source_digest(r.source)
	r.session, r.authorized_ms = txt("session"), 1000
	testing.expect(t, source_valid(&r.source))

	good := Evidence{
		session = txt("session"), workflow = txt("flow"), completed = true, started_ms = 1000, ended_ms = 1000,
		prior = list("e0"), step_count = 2, snapshot_ok = true,
	}
	good.steps[0] = Step{id = txt("implement"), execution = txt("e1"), completed = true, verified = true}
	good.steps[1] = Step{id = txt("check"), execution = txt("e2"), completed = true, verified = true}
	good.observed.n = 2
	good.observed.at[0] = Item{id = txt("report"), length = 4, digest = sha256(transmute([]u8)string("done"))}
	good.observed.at[1] = Item{id = txt("notes"), length = 2, digest = sha256(transmute([]u8)string("ok"))}
	good.granted = good.observed
	accepted := good
	testing.expect(t, evidence_ok(&r, &accepted))

	e := good
	e.snapshot_ok = false
	rejects(t, &r, e)
	e = good
	e.session = txt("other")
	rejects(t, &r, e)
	e = good
	e.has_parent = true
	rejects(t, &r, e)
	e = good
	e.workflow = txt("other")
	rejects(t, &r, e)
	e = good
	e.completed = false
	rejects(t, &r, e)
	e = good
	e.started_ms = 999
	rejects(t, &r, e)
	e = good
	e.ended_ms = 999
	rejects(t, &r, e)
	e = good
	e.prior = {}
	rejects(t, &r, e)
	e = good
	e.step_count = 1
	rejects(t, &r, e)
	e = good
	e.steps[1].id = txt("foreign")
	rejects(t, &r, e)
	e = good
	e.steps[1].id = e.steps[0].id
	rejects(t, &r, e)
	e = good
	e.steps[1].execution = e.steps[0].execution
	rejects(t, &r, e)
	e = good
	e.steps[1].execution = txt("e0")
	rejects(t, &r, e)
	e = good
	e.steps[1].completed = false
	rejects(t, &r, e)
	e = good
	e.steps[1].verified = false
	rejects(t, &r, e)
	e = good
	e.observed.n = 1
	rejects(t, &r, e)
	e = good
	e.observed.at[0], e.observed.at[1] = e.observed.at[1], e.observed.at[0]
	rejects(t, &r, e)
	e = good
	e.observed.at[1] = e.observed.at[0]
	e.granted = e.observed
	rejects(t, &r, e)
	e = good
	e.observed.at[1].length += 1
	rejects(t, &r, e)
	e = good
	e.observed.at[1].digest[0] ~= 1
	rejects(t, &r, e)
	e = good
	e.observed.at[1].id = txt("foreign")
	e.granted = e.observed
	rejects(t, &r, e)

	s := r.source
	s.open_claim = true
	unusable(t, s)
	s = r.source
	s.live_lease = true
	unusable(t, s)
	s = r.source
	s.superseded = 3
	unusable(t, s)
	s = r.source
	s.outcome = txt("unresolved")
	unusable(t, s)
	s = r.source
	s.resume_step = txt("foreign")
	unusable(t, s)
	s = r.source
	s.required = list("implement", "implement")
	unusable(t, s)
	s = r.source
	s.handover = {}
	unusable(t, s)
	s = r.source
	s.workflow = txt("other")
	testing.expect(t, !source_valid(&s))

	// The digest needs no allocator, up to the longest source.
	saved := context.temp_allocator
	context.temp_allocator = mem.nil_allocator()
	defer context.temp_allocator = saved
	short := r.source
	// magic 8, seven texts 65, numbers 64, content 32, flags 2, three lists 35
	digests_as_written(t, short, 206)
	valid := largest(txt("reconciled"))
	valid.digest = source_digest(valid)
	digests_as_written(t, valid, 3990)
	testing.expect(t, source_valid(&valid))
	// The last byte of the last field, under the old digest.
	changed := valid
	changed.prior.at[MAX_LIST - 1].b[MAX_ID - 1] = 'b'
	testing.expect(t, !source_valid(&changed))

	widest := largest(longest(30))
	digests_as_written(t, widest, 4108)
	testing.expect_value(t, SOURCE_WIRE_MAX, 4108)

	// A short destination gives no digest and leaves the source as it was.
	before := widest
	room: [SOURCE_WIRE_MAX]u8
	digest, bounded := source_digest_checked(widest, room[:SOURCE_WIRE_MAX - 1])
	testing.expect(t, !bounded && digest == (Digest{}))
	testing.expect(t, widest == before)

	// Lengths past their bounds are refused before anything is sliced by them.
	long_text := valid
	long_text.outcome.n = MAX_ID + 1
	long_list := valid
	long_list.prior.n = MAX_LIST + 1
	for bad in ([2]Source{long_text, long_list}) {
		probe := bad
		_, ok := source_digest_checked(probe, room[:])
		testing.expect(t, !ok && source_digest(probe) == (Digest{}))
		probe.digest = {}
		testing.expect(t, !source_valid(&probe))
		probe.digest = bad.digest
		testing.expect(t, probe == bad, "a refused source was changed")
	}
	// The failure latches: a later field that would fit is not written.
	latched := Wire{writing = true, out = mem.buffer_from_slice(room[:])}
	over := long_text.outcome
	number := u64(1)
	wire_text(&latched, &over)
	wire_u64(&latched, &number)
	testing.expect(t, latched.bad && len(latched.out) == 1 && over.n == MAX_ID + 1)

	// The longest record, and one byte less room for it.
	record := Record{
		source = widest, attempt = longest(1), session = longest(2), decision = longest(3), actor = longest(4),
		host = longest(5), hops = 11, generation = 12, fence = 13, phase = .Settled, reserved_ms = 14,
		authorized_ms = 15, expiry_ms = 16,
		receipt = {old_fence = 17, expiry_ms = 18, successor = 19, revision = 20, disposition = DISPOSITION_SUCCEEDED, settled_ms = 21},
	}
	record.source.digest[31], record.verifier[0], record.receipt.verifier[1], record.receipt.payload[2] = 1, 2, 3, 4
	want: Expected
	expect_body(&want, record.source)
	put(&want, record.source.digest[:])
	for id in ([5]Text{record.attempt, record.session, record.decision, record.actor, record.host}) {put_id(&want, id)}
	for v in ([3]u64{record.hops, record.generation, record.fence}) {put_word(&want, v)}
	put_byte(&want, 1)
	for v in ([3]u64{record.reserved_ms, record.authorized_ms, record.expiry_ms}) {put_word(&want, v)}
	put(&want, record.verifier[:])
	put(&want, record.receipt.verifier[:])
	for v in ([4]u64{record.receipt.old_fence, record.receipt.expiry_ms, record.receipt.successor, record.receipt.revision}) {put_word(&want, v)}
	put_byte(&want, record.receipt.disposition)
	put(&want, record.receipt.payload[:])
	put_word(&want, record.receipt.settled_ms)
	testing.expect_value(t, want.n, 4963)
	out: [4963]u8
	for size in ([2]int{4963, 4962}) {
		w := Wire{writing = true, out = mem.buffer_from_slice(out[:size])}
		local := record
		wire_record(&w, &local)
		testing.expectf(t, w.bad == (size < 4963), "room %d: bad %v", size, w.bad)
		testing.expect(t, local == record)
		if size == 4963 {testing.expect(t, string(w.out[:]) == string(want.bytes[:want.n]))}
	}
}
