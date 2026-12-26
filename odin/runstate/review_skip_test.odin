#+test
package runstate

// Operator Skip decisions at a verified Review boundary. Counts, limit
// priority, refused commands and replay equality through the public decisions.

import "core:testing"
import fc "../flowcore"
import rp "../reviewpersist"

@(private = "file")
SKIP_PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
Skip_Rig :: struct {
	plan: ^fc.Plan,
	cur, scratch: ^Review_Workspace,
	header: Review_Header,
	clock: u64,
	records: [dynamic]Review_Record,
}

@(private = "file")
sk_digest :: proc(n: u8) -> (d: [32]u8) {
	d[0] = n
	return
}

@(private = "file")
sk_new :: proc(t: ^testing.T, limit: u32 = 16) -> (r: Skip_Rig, ok: bool) {
	plan, code := fc.plan_compile(transmute([]u8)string(SKIP_PLAN), context.allocator)
	testing.expect_value(t, code, fc.Code.None)
	if code != .None || plan == nil {return {}, false}
	r.plan = plan
	r.cur, r.scratch = new(Review_Workspace), new(Review_Workspace)
	r.header = {
		base = {identity = {run_id = 7, definition = {0 = 1}, policy = {0 = 2}}, limit = limit, deadline_ms = 1000},
		steps = {1, 2, 3, 4}, contract = {0 = 3},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, device = 5, inode = 6,
	}
	ok = review_create(r.cur, plan, r.header)
	testing.expect(t, ok)
	return
}

@(private = "file")
sk_free :: proc(r: ^Skip_Rig) {
	free(r.cur)
	free(r.scratch)
	fc.plan_release(&r.plan)
	delete(r.records)
}

@(private = "file")
sk_step :: proc(r: ^Skip_Rig, c: Review_Command, cancel := false, at: u64 = 0) -> Review_Decision {
	r.clock += 1
	now := at if at != 0 else r.clock
	d := review_prepare(r.cur, r.plan, r.header.base.identity, r.cur.revision, {now_ms = now, cancel = cancel}, c, r.scratch)
	if d.status == .Prepared {
		append(&r.records, d.record)
		r.cur, r.scratch = r.scratch, r.cur
	}
	return d
}

// One whole role with the evidence that the role needs.
@(private = "file")
sk_play :: proc(t: ^testing.T, r: ^Skip_Rig, verdict: fc.Review_Verdict, tree: u8, set: u8 = 0) -> bool {
	d := sk_step(r, {event = {op = .Reserve}})
	if !testing.expect(t, d.status == .Prepared && d.record.has_issued) {return false}
	key := d.record.issued
	if !testing.expect_value(t, sk_step(r, {event = {op = .Dispatch, key = key, claim = r.cur.conv.claim}}).status, Status.Prepared) {return false}
	e := Review_Evidence{input = sk_digest(1), tree = sk_digest(tree)}
	if verdict != .Repaired {e.proof = sk_digest(tree + 1)}
	if verdict == .Rejected {
		e.findings = sk_digest(set)
		e.findings_ref = {size = 40, hash = sk_digest(set + 100)}
	}
	c := Review_Command{
		event = {op = .Complete, key = key, claim = r.cur.conv.claim, content = r.cur.gate.revision, outcome = .Success, verdict = verdict},
		evidence = e, output = {size = 40, hash = sk_digest(77)},
	}
	return testing.expect_value(t, sk_step(r, c).status, Status.Prepared)
}

@(private = "file")
sk_command :: proc(r: ^Skip_Rig) -> Review_Command {
	return Review_Command{
		event = {op = .Skip, claim = r.cur.conv.claim, content = r.cur.gate.revision},
		evidence = {tree = r.cur.verify.tree, proof = r.cur.verify.proof},
	}
}

@(private = "file")
sk_counts :: proc(t: ^testing.T, r: ^Skip_Rig, visits, streak: u32, loc := #caller_location) {
	testing.expect_value(t, r.cur.conv.visits, visits, loc = loc)
	testing.expect_value(t, r.cur.conv.streak, streak, loc = loc)
}

@(test)
review_skip_four_visits_cap_without_work_or_sink :: proc(t: ^testing.T) {
	r, ok := sk_new(t)
	if !ok {return}
	defer sk_free(&r)
	if !sk_play(t, &r, .Passed, 20) {return}
	for n in u32(1)..=4 {
		used, attempts, tree, proof := r.cur.scheduler.used, r.cur.highest_attempt, r.cur.tree, r.cur.verify.proof
		d := sk_step(&r, sk_command(&r))
		testing.expect_value(t, d.status, Status.Prepared)
		testing.expect(t, !d.record.has_issued && !d.record.has_closed)
		testing.expect(t, r.cur.scheduler.used == used && r.cur.highest_attempt == attempts && r.cur.tree == tree && r.cur.verify.proof == proof)
		sk_counts(t, &r, n, 0)
		testing.expect(t, !r.cur.gate.approved && !r.cur.gate.accepted && r.cur.gate.pending == .Review)
	}
	end, terminal := review_terminal_view(r.cur)
	testing.expect(t, terminal && end.cause == .Failed && end.used == 1 && end.sink == (Ref{}) && end.uncertain_count == 0)
	testing.expect_value(t, r.cur.stop, Review_Stop.Cap)
	testing.expect_value(t, sk_step(&r, sk_command(&r)).status, Status.Frozen)
}

@(test)
review_skip_keeps_the_streak_and_the_cap_wins_at_equality :: proc(t: ^testing.T) {
	r, ok := sk_new(t)
	if !ok {return}
	defer sk_free(&r)
	if !sk_play(t, &r, .Passed, 20) || !sk_play(t, &r, .Rejected, 20, 1) {return}
	sk_counts(t, &r, 1, 1)
	// A pending Repair and then a pending Verify are the wrong boundary.
	wrong := Review_Command{event = {op = .Skip, claim = r.cur.conv.claim, content = r.cur.gate.revision}, evidence = {tree = sk_digest(20), proof = sk_digest(21)}}
	testing.expect_value(t, sk_step(&r, wrong).status, Status.Invalid)
	if !sk_play(t, &r, .Repaired, 30) {return}
	wrong = {event = {op = .Skip, claim = r.cur.conv.claim, content = r.cur.gate.revision}, evidence = {tree = sk_digest(30), proof = sk_digest(31)}}
	testing.expect_value(t, sk_step(&r, wrong).status, Status.Invalid)
	sk_counts(t, &r, 1, 1)
	if !sk_play(t, &r, .Passed, 30) {return}
	findings := r.cur.findings
	testing.expect_value(t, sk_step(&r, sk_command(&r)).status, Status.Prepared)
	sk_counts(t, &r, 2, 1)
	testing.expect(t, r.cur.conv.has_previous && r.cur.conv.previous == sk_digest(1) && r.cur.findings == findings)
	if !sk_play(t, &r, .Rejected, 30, 1) {return}
	sk_counts(t, &r, 3, 2)
	testing.expect_value(t, r.cur.stop, Review_Stop.Repeat)

	s, built := sk_new(t)
	if !built {return}
	defer sk_free(&s)
	if !sk_play(t, &s, .Passed, 20) || !sk_play(t, &s, .Rejected, 20, 1) || !sk_play(t, &s, .Repaired, 30) || !sk_play(t, &s, .Passed, 30) {return}
	testing.expect_value(t, sk_step(&s, sk_command(&s)).status, Status.Prepared)
	if !sk_play(t, &s, .Rejected, 30, 2) || !sk_play(t, &s, .Repaired, 40) || !sk_play(t, &s, .Passed, 40) {return}
	sk_counts(t, &s, 3, 1)
	if !sk_play(t, &s, .Rejected, 40, 2) {return}
	sk_counts(t, &s, 4, 2)
	testing.expect_value(t, s.cur.stop, Review_Stop.Cap)
}

@(test)
review_skip_then_pass_clears_the_streak_and_still_needs_accept :: proc(t: ^testing.T) {
	r, ok := sk_new(t)
	if !ok {return}
	defer sk_free(&r)
	if !sk_play(t, &r, .Passed, 20) || !sk_play(t, &r, .Rejected, 20, 1) || !sk_play(t, &r, .Repaired, 30) || !sk_play(t, &r, .Passed, 30) {return}
	testing.expect_value(t, sk_step(&r, sk_command(&r)).status, Status.Prepared)
	if !sk_play(t, &r, .Passed, 30) {return}
	sk_counts(t, &r, 2, 0)
	testing.expect(t, !r.cur.conv.has_previous && r.cur.gate.approved && !r.cur.gate.accepted)
	_, terminal := review_terminal_view(r.cur)
	testing.expect(t, !terminal)
	// An approved boundary has no Skip.
	testing.expect_value(t, sk_step(&r, sk_command(&r)).status, Status.Invalid)
	if !sk_play(t, &r, .Accepted, 30) {return}
	end, done := review_terminal_view(r.cur)
	testing.expect(t, done && end.cause == .Succeeded && end.sink.size == 40)
}

@(test)
review_skip_refuses_contradictory_stale_and_live_commands :: proc(t: ^testing.T) {
	r, ok := sk_new(t)
	if !ok {return}
	defer sk_free(&r)
	// Before Verify there is no proof to skip over.
	early := Review_Command{event = {op = .Skip, claim = 1}, evidence = {tree = sk_digest(20), proof = sk_digest(21)}}
	testing.expect_value(t, sk_step(&r, early).status, Status.Invalid)
	if !sk_play(t, &r, .Passed, 20) {return}
	before := r.cur^
	good := sk_command(&r)
	bad: [8]Review_Command
	for &c in bad {c = good}
	bad[0].key.attempt = 1
	bad[1].outcome = .Success
	bad[2].reason = .Cancel
	bad[3].verdict = .Passed
	bad[4].output = {size = 1, hash = sk_digest(1)}
	bad[5].evidence.input = sk_digest(1)
	bad[6].evidence.findings = sk_digest(1)
	bad[7].evidence.findings_ref = {size = 1, hash = sk_digest(1)}
	for c, i in bad {
		testing.expectf(t, sk_step(&r, c).status == .Invalid, "contradiction %d", i)
	}
	stale: [4]Review_Command
	for &c in stale {c = good}
	stale[0].claim += 1
	stale[1].content += 1
	stale[2].evidence.tree = sk_digest(99)
	stale[3].evidence.proof = sk_digest(99)
	for c, i in stale {
		testing.expectf(t, sk_step(&r, c).status == .Stale, "stale %d", i)
	}
	wrong := review_prepare(r.cur, r.plan, r.header.base.identity, r.cur.revision + 1, {now_ms = 5}, good, r.scratch)
	testing.expect_value(t, wrong.status, Status.Rejected_Revision)
	outsider := r.header.base.identity
	outsider.run_id += 1
	other := review_prepare(r.cur, r.plan, outsider,r.cur.revision, {now_ms = 5}, good, r.scratch)
	testing.expect_value(t, other.status, Status.Rejected_Identity)
	testing.expect(t, r.cur^ == before)
	// A reserved Review is live work.
	testing.expect_value(t, sk_step(&r, {event = {op = .Reserve}}).status, Status.Prepared)
	testing.expect_value(t, sk_step(&r, sk_command(&r)).status, Status.Invalid)
	sk_counts(t, &r, 0, 0)
}

@(test)
review_skip_loses_to_cancel_and_deadline_equality :: proc(t: ^testing.T) {
	// Cancel, exact deadline and a clock that moved backwards.
	for at in ([3]u64{0, 1000, 1}) {
		cancel := at == 0
		r, ok := sk_new(t)
		if !ok {return}
		defer sk_free(&r)
		if !sk_play(t, &r, .Passed, 20) {return}
		d := sk_step(&r, sk_command(&r), cancel, at)
		testing.expect_value(t, d.status, Status.Prepared)
		testing.expect(t, d.record.event.op != .Skip)
		sk_counts(t, &r, 0, 0)
		end, terminal := review_terminal_view(r.cur)
		testing.expect(t, terminal && end.cause == (Cause.Cancelled if cancel else Cause.Timeout))
	}
}

@(test)
review_skip_replays_to_an_equal_head_and_rejects_altered_records :: proc(t: ^testing.T) {
	r, ok := sk_new(t)
	if !ok {return}
	defer sk_free(&r)
	if !sk_play(t, &r, .Passed, 20) {return}
	testing.expect_value(t, sk_step(&r, sk_command(&r)).status, Status.Prepared)
	testing.expect_value(t, sk_step(&r, {event = {op = .Claim}}).status, Status.Prepared)
	testing.expect_value(t, sk_step(&r, sk_command(&r)).status, Status.Prepared)

	a, b := new(Review_Workspace), new(Review_Workspace)
	defer free(a)
	defer free(b)
	testing.expect(t, review_create(a, r.plan, r.header))
	head, spare := a, b
	for record in r.records {
		if !testing.expect(t, review_apply_record(head, r.plan, record, spare)) {return}
		head, spare = spare, head
	}
	testing.expect(t, head^ == r.cur^)

	last := r.records[len(r.records)-1]
	testing.expect_value(t, last.event.op, Review_Op.Skip)
	altered: [5]Review_Record
	for &v in altered {v = last}
	altered[0].visits -= 1
	altered[1].streak += 1
	altered[2].approved = true
	altered[3].event.claim -= 1
	altered[4].evidence.proof = sk_digest(99)
	// Rebuild the predecessor and offer each altered frame.
	testing.expect(t, review_create(a, r.plan, r.header))
	head, spare = a, b
	for record in r.records[:len(r.records)-1] {
		if !testing.expect(t, review_apply_record(head, r.plan, record, spare)) {return}
		head, spare = spare, head
	}
	for record, i in altered {
		testing.expectf(t, !review_apply_record(head, r.plan, record, spare), "altered %d", i)
	}
}
