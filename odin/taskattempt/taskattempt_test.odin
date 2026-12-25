#+test
package taskattempt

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
}
