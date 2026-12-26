#+test
package runstate

import "core:testing"
import fc "../flowcore"
import rp "../reviewpersist"

// start -> verify -> review, review picks repair on "x" or accept otherwise.
// Only the four agent steps matter. The review kernel never reads a route.
@(private = "file")
REVIEW_PLAN :: `{"format":"noko-local-v1","id":"rv","entryStepId":"start",
 "nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
 "steps":[{"id":"start","nodeId":"seed"},{"id":"v","nodeId":"ag"},{"id":"r","nodeId":"ag"},{"id":"p","nodeId":"ag"},{"id":"a","nodeId":"ag"}],
 "transitions":[
 {"fromStepId":"start","target":{"kind":"local","toStepId":"v"}},
 {"fromStepId":"v","target":{"kind":"local","toStepId":"r"}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"a","otherwise":true}},
 {"fromStepId":"r","target":{"kind":"local","toStepId":"p","equals":"x"}},
 {"fromStepId":"p","target":{"kind":"local","toStepId":"a"}}]}`

@(private = "file")
digest :: proc(n: u8) -> (d: [32]u8) {
	d[0] = n
	return
}

@(private = "file")
Rig :: struct {
	plan: ^fc.Plan,
	cur, scratch: ^Review_Workspace,
	header: Review_Header,
	clock: u64,
	records: [dynamic]Review_Record,
}

@(private = "file")
rig_new :: proc(t: ^testing.T, limit: u32 = 16) -> (r: Rig, ok: bool) {
	plan, code := fc.plan_compile(transmute([]u8)string(REVIEW_PLAN), context.allocator)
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
rig_free :: proc(r: ^Rig) {
	free(r.cur)
	free(r.scratch)
	fc.plan_release(&r.plan)
	delete(r.records)
}

@(private = "file")
step :: proc(r: ^Rig, c: Review_Command) -> Review_Decision {
	r.clock += 1
	d := review_prepare(r.cur, r.plan, r.header.base.identity, r.cur.revision, {now_ms = r.clock}, c, r.scratch)
	if d.status == .Prepared {
		append(&r.records, d.record)
		r.cur, r.scratch = r.scratch, r.cur
	}
	return d
}

@(private = "file")
reserve :: proc(r: ^Rig) -> (key: Key, ok: bool) {
	d := step(r, {event = {op = .Reserve}})
	return d.record.issued, d.status == .Prepared && d.record.has_issued
}

@(private = "file")
complete :: proc(r: ^Rig, key: Key, verdict: fc.Review_Verdict, e: Review_Evidence) -> Status {
	c := Review_Command{
		event = {op = .Complete, key = key, claim = r.cur.conv.claim, content = r.cur.gate.revision, outcome = .Success, verdict = verdict},
		evidence = e, output = {size = 40, hash = digest(77)},
	}
	return step(r, c).status
}

// One whole role. It reserves, dispatches and completes with the evidence.
@(private = "file")
play :: proc(r: ^Rig, verdict: fc.Review_Verdict, e: Review_Evidence) -> Status {
	key, ok := reserve(r)
	if !ok {return .Invalid}
	if d := step(r, {event = {op = .Dispatch, key = key, claim = r.cur.conv.claim}}); d.status != .Prepared {return d.status}
	return complete(r, key, verdict, e)
}

@(private = "file")
ev_verify :: proc(tree, proof: u8) -> Review_Evidence {
	return {input = digest(1), tree = digest(tree), proof = digest(proof)}
}

@(private = "file")
ev_reject :: proc(tree, proof, set: u8) -> (e: Review_Evidence) {
	e = ev_verify(tree, proof)
	e.findings = digest(set)
	e.findings_ref = {size = 40, hash = digest(set + 100)}
	return
}

@(private = "file")
ev_repair :: proc(tree: u8) -> Review_Evidence {
	return {input = digest(1), tree = digest(tree)}
}

@(test)
review_happy_path_six_starts_and_one_sink :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	testing.expect_value(t, play(&r, .Passed, ev_verify(20, 21)), Status.Prepared)
	testing.expect_value(t, play(&r, .Rejected, ev_reject(20, 21, 1)), Status.Prepared)
	view, _ := review_view(r.cur)
	testing.expect(t, view.pending == .Repair && !view.verified && !view.approved)
	testing.expect(t, view.visits == 1 && view.streak == 1 && view.claim == 1)
	testing.expect_value(t, play(&r, .Repaired, ev_repair(22)), Status.Prepared)
	testing.expect_value(t, play(&r, .Passed, ev_verify(22, 23)), Status.Prepared)
	testing.expect_value(t, play(&r, .Passed, ev_verify(22, 23)), Status.Prepared)
	view, _ = review_view(r.cur)
	testing.expect(t, view.pending == .Accept && view.verified && view.approved && view.content == 1 && view.streak == 0)
	testing.expect_value(t, play(&r, .Accepted, ev_verify(22, 23)), Status.Prepared)
	end, terminal := review_terminal_view(r.cur)
	testing.expect(t, terminal && end.cause == .Succeeded && end.used == 6 && end.sink.size == 40)
	view, _ = review_view(r.cur)
	testing.expect(t, view.accepted && view.stop == .None)
	// Terminal state is frozen, so no second sink and no more work.
	testing.expect_value(t, step(&r, {event = {op = .Reserve}}).status, Status.Frozen)
	testing.expect_value(t, step(&r, {event = {op = .Claim}}).status, Status.Frozen)
	receipt, has := review_receipt(r.cur, end.decisive.ticket)
	testing.expect(t, has && receipt.disposition == .Success && receipt.claim == 1)
}

@(private = "file")
rejection_rounds :: proc(t: ^testing.T, r: ^Rig, sets: []u8) {
	tree := u8(20)
	for set, i in sets {
		testing.expect_value(t, play(r, .Passed, ev_verify(tree, 21)), Status.Prepared)
		testing.expect_value(t, play(r, .Rejected, ev_reject(tree, 21, set)), Status.Prepared)
		if _, done := review_terminal_view(r.cur); done {
			testing.expect_value(t, i, len(sets) - 1)
			return
		}
		tree += 2
		testing.expect_value(t, play(r, .Repaired, ev_repair(tree)), Status.Prepared)
	}
}

@(test)
review_repeat_stop_survives_repair_and_verification :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	rejection_rounds(t, &r, {1, 1})
	end, terminal := review_terminal_view(r.cur)
	view, _ := review_view(r.cur)
	testing.expect(t, terminal && end.cause == .Failed && view.stop == .Repeat)
	testing.expect(t, view.visits == 2 && view.streak == 2 && !view.accepted)
	// An unfunded or later repair is never scheduled after the stop.
	testing.expect_value(t, step(&r, {event = {op = .Reserve}}).status, Status.Frozen)
}

@(test)
review_changed_sets_restart_the_streak :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	rejection_rounds(t, &r, {1, 2, 2})
	end, terminal := review_terminal_view(r.cur)
	view, _ := review_view(r.cur)
	testing.expect(t, terminal && end.cause == .Failed && view.stop == .Repeat)
	testing.expect(t, view.visits == 3 && view.streak == 2)
}

@(test)
review_cap_has_priority_over_repeat :: proc(t: ^testing.T) {
	r, ok := rig_new(t, 32)
	if !ok {return}
	defer rig_free(&r)
	rejection_rounds(t, &r, {1, 2, 3, 3})
	_, terminal := review_terminal_view(r.cur)
	view, _ := review_view(r.cur)
	testing.expect(t, terminal && view.stop == .Cap && view.visits == 4 && view.streak == 2)
}

@(test)
review_stale_generation_changes_nothing :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	saved := new(Review_Workspace)
	defer free(saved)
	key, reserved := reserve(&r)
	testing.expect(t, reserved)
	claim := step(&r, {event = {op = .Claim}})
	testing.expect(t, claim.status == .Prepared && claim.record.claim == 2)
	saved^ = r.cur^
	// The old generation and a fenced reservation both fail closed.
	for generation in u64(1)..=u64(2) {
		d := step(&r, {event = {op = .Dispatch, key = key, claim = generation}})
		testing.expect_value(t, d.status, Status.Stale)
		testing.expect(t, r.cur^ == saved^)
	}
	recovered := step(&r, {event = {op = .Recover}})
	testing.expect(t, recovered.status == .Prepared && recovered.record.has_issued)
	fresh := recovered.record.issued
	testing.expect(t, fresh.ticket == key.ticket && fresh.attempt != key.attempt)
	saved^ = r.cur^
	testing.expect_value(t, step(&r, {event = {op = .Dispatch, key = key, claim = 2}}).status, Status.Stale)
	testing.expect_value(t, step(&r, {event = {op = .Dispatch, key = fresh, claim = 1}}).status, Status.Stale)
	testing.expect(t, r.cur^ == saved^)
	testing.expect_value(t, step(&r, {event = {op = .Dispatch, key = fresh, claim = 2}}).status, Status.Prepared)
	// A reopen with a dispatched effect and no receipt is uncertain.
	testing.expect_value(t, step(&r, {event = {op = .Claim}}).status, Status.Prepared)
	testing.expect_value(t, step(&r, {event = {op = .Recover}}).status, Status.Prepared)
	end, terminal := review_terminal_view(r.cur)
	testing.expect(t, terminal && end.cause == .Ambiguous && end.uncertain_count == 1 && end.uncertain[0] == fresh)
	// A late reply from the earlier generation cannot publish.
	late := Review_Command{event = {op = .Complete, key = fresh, claim = 2, content = 1, outcome = .Success, verdict = .Passed}, evidence = ev_verify(20, 21), output = {size = 4, hash = digest(9)}}
	testing.expect_value(t, step(&r, late).status, Status.Frozen)
}

@(test)
review_clean_reopen_claims_without_recovery :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	for want in u64(2)..=u64(4) {
		testing.expect_value(t, step(&r, {event = {op = .Claim}}).status, Status.Prepared)
		testing.expect_value(t, r.cur.conv.claim, want)
		testing.expect_value(t, step(&r, {event = {op = .Recover}}).status, Status.Idle)
	}
	testing.expect_value(t, play(&r, .Passed, ev_verify(20, 21)), Status.Prepared)
	receipt, has := review_receipt(r.cur, r.cur.receipts[0].ticket)
	testing.expect(t, has && receipt.claim == 4)
}

@(test)
review_malformed_evidence_is_rejected_before_effects :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	saved := new(Review_Workspace)
	defer free(saved)
	key, reserved := reserve(&r)
	testing.expect(t, reserved)
	testing.expect_value(t, step(&r, {event = {op = .Dispatch, key = key, claim = 1}}).status, Status.Prepared)
	saved^ = r.cur^
	bad := [?]struct{verdict: fc.Review_Verdict, e: Review_Evidence}{
		{.Passed, {input = digest(1), tree = digest(20)}},
		{.Passed, {input = digest(1), proof = digest(21)}},
		{.Passed, {tree = digest(20), proof = digest(21)}},
		{.Passed, ev_reject(20, 21, 1)},
		{.Rejected, ev_verify(20, 21)},
		{.Accepted, ev_verify(20, 21)},
		{.Invalid, ev_verify(20, 21)},
	}
	for item in bad {
		testing.expect_value(t, complete(&r, key, item.verdict, item.e), Status.Invalid)
		testing.expect(t, r.cur^ == saved^)
	}
	// The current reservation pair is the live claim and gate content revision.
	live_claim, live_content := r.cur.conv.claim, r.cur.gate.revision
	wrong := Review_Command{event = {op = .Complete, key = key, claim = live_claim, content = live_content + 8, outcome = .Success, verdict = .Passed}, evidence = ev_verify(20, 21), output = {size = 4, hash = digest(9)}}
	testing.expect_value(t, step(&r, wrong).status, Status.Stale)
	wrong.event.content = live_content
	wrong.output = {}
	testing.expect_value(t, step(&r, wrong).status, Status.Invalid)
	wrong.output = {size = 4, hash = digest(9)}
	wrong.key.attempt += 1
	testing.expect_value(t, step(&r, wrong).status, Status.Stale)
	testing.expect(t, r.cur^ == saved^)
	testing.expect_value(t, complete(&r, key, .Passed, ev_verify(20, 21)), Status.Prepared)

	// Review evidence must be bound to the current proof and snapshot.
	key, reserved = reserve(&r)
	testing.expect(t, reserved)
	testing.expect_value(t, step(&r, {event = {op = .Dispatch, key = key, claim = 1}}).status, Status.Prepared)
	saved^ = r.cur^
	forged := [?]struct{verdict: fc.Review_Verdict, e: Review_Evidence}{
		{.Passed, ev_verify(99, 21)},
		{.Passed, ev_verify(20, 99)},
		{.Passed, ev_reject(20, 21, 1)},
		{.Rejected, ev_verify(20, 21)},
		{.Rejected, ev_reject(99, 21, 1)},
		{.Repaired, ev_repair(20)},
	}
	for item in forged {
		testing.expect_value(t, complete(&r, key, item.verdict, item.e), Status.Invalid)
		testing.expect(t, r.cur^ == saved^)
	}
	testing.expect_value(t, complete(&r, key, .Passed, ev_verify(20, 21)), Status.Prepared)
}

@(test)
review_accept_needs_both_current_proofs :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	testing.expect_value(t, play(&r, .Passed, ev_verify(20, 21)), Status.Prepared)
	// Accept is not issuable before approval.
	saved := new(Review_Workspace)
	defer free(saved)
	testing.expect_value(t, play(&r, .Passed, ev_verify(20, 21)), Status.Prepared)
	key, reserved := reserve(&r)
	testing.expect(t, reserved)
	testing.expect_value(t, step(&r, {event = {op = .Dispatch, key = key, claim = 1}}).status, Status.Prepared)
	saved^ = r.cur^
	testing.expect_value(t, complete(&r, key, .Accepted, ev_verify(22, 21)), Status.Invalid)
	testing.expect_value(t, complete(&r, key, .Accepted, ev_verify(20, 22)), Status.Invalid)
	testing.expect(t, r.cur^ == saved^)
	testing.expect_value(t, complete(&r, key, .Accepted, ev_verify(20, 21)), Status.Prepared)
}

@(test)
review_failure_outcomes_never_approve :: proc(t: ^testing.T) {
	outcomes := [?]Outcome{.Failed, .Timeout, .Cancelled, .Internal, .Out_Of_Memory}
	causes := [?]Cause{.Failed, .Timeout, .Cancelled, .Internal, .Out_Of_Memory}
	for outcome, i in outcomes {
		r, ok := rig_new(t)
		if !ok {return}
		testing.expect_value(t, play(&r, .Passed, ev_verify(20, 21)), Status.Prepared)
		key, reserved := reserve(&r)
		testing.expect(t, reserved)
		testing.expect_value(t, step(&r, {event = {op = .Dispatch, key = key, claim = 1}}).status, Status.Prepared)
		fail := Review_Command{event = {op = .Complete, key = key, claim = 1, content = 0, outcome = outcome}}
		testing.expect_value(t, step(&r, fail).status, Status.Prepared)
		end, terminal := review_terminal_view(r.cur)
		view, _ := review_view(r.cur)
		testing.expect(t, terminal && end.cause == causes[i] && !view.verified && !view.approved && !view.accepted)
		rig_free(&r)
	}
}

@(test)
review_changed_tree_invalidates_both_proofs :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	testing.expect_value(t, play(&r, .Passed, ev_verify(20, 21)), Status.Prepared)
	same := Review_Command{event = {op = .Invalidate}, evidence = {tree = digest(20)}}
	testing.expect_value(t, step(&r, same).status, Status.Invalid)
	extra := Review_Command{event = {op = .Invalidate}, evidence = {tree = digest(30), proof = digest(1)}}
	testing.expect_value(t, step(&r, extra).status, Status.Invalid)
	changed := Review_Command{event = {op = .Invalidate}, evidence = {tree = digest(30)}}
	testing.expect_value(t, step(&r, changed).status, Status.Prepared)
	view, _ := review_view(r.cur)
	end, terminal := review_terminal_view(r.cur)
	testing.expect(t, terminal && end.cause == .Failed && view.stop == .Tree_Changed && !view.verified && !view.approved)
}

@(test)
review_budget_is_exact_and_never_refunded :: proc(t: ^testing.T) {
	r, ok := rig_new(t, 5)
	if !ok {return}
	defer rig_free(&r)
	testing.expect_value(t, play(&r, .Passed, ev_verify(20, 21)), Status.Prepared)
	testing.expect_value(t, play(&r, .Rejected, ev_reject(20, 21, 1)), Status.Prepared)
	testing.expect_value(t, play(&r, .Repaired, ev_repair(22)), Status.Prepared)
	testing.expect_value(t, play(&r, .Passed, ev_verify(22, 21)), Status.Prepared)
	testing.expect_value(t, play(&r, .Passed, ev_verify(22, 21)), Status.Prepared)
	// One short for Accept freezes with the step limit and no success.
	testing.expect_value(t, step(&r, {event = {op = .Reserve}}).status, Status.Prepared)
	end, terminal := review_terminal_view(r.cur)
	view, _ := review_view(r.cur)
	testing.expect(t, terminal && end.cause == .Step_Limit && !view.accepted && end.used == 5)
}

@(private = "file")
Feed :: struct {
	records: []Review_Record,
	next: int,
}

@(private = "file")
feed_read :: proc(ctx: rawptr, current: ^Review_Workspace) -> (Review_Record, Read_Status) {
	f := cast(^Feed)ctx
	if f.next >= len(f.records) {return {}, .End}
	f.next += 1
	return f.records[f.next-1], .Next
}

@(private = "file")
rebuild_with :: proc(r: ^Rig, records: []Review_Record) -> (head: ^Review_Workspace, ok: bool, a, b: ^Review_Workspace) {
	a, b = new(Review_Workspace), new(Review_Workspace)
	feed := Feed{records = records}
	head, ok = review_rebuild(a, b, r.plan, r.header, r.header.base.identity, u64(len(records)) + 1, feed_read, &feed)
	return
}

@(test)
review_rebuild_matches_and_rejects_tampered_records :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	testing.expect_value(t, play(&r, .Passed, ev_verify(20, 21)), Status.Prepared)
	testing.expect_value(t, step(&r, {event = {op = .Claim}}).status, Status.Prepared)
	testing.expect_value(t, play(&r, .Rejected, ev_reject(20, 21, 1)), Status.Prepared)
	head, rebuilt, a, b := rebuild_with(&r, r.records[:])
	live, _ := review_view(r.cur)
	again, _ := review_view(head)
	testing.expect(t, rebuilt && live == again && head.revision == r.cur.revision)
	free(a)
	free(b)

	count := len(r.records)
	for kind in 0..<6 {
		copied := make([]Review_Record, count)
		copy(copied, r.records[:])
		switch kind {
		case 0: copied[2].verified = !copied[2].verified
		case 1: copied[2].evidence.proof[0] ~= 1
		case 2: copied[1].claim += 1
		case 3: copied[3].claim = 3
		case 4: copied[0], copied[1] = copied[1], copied[0]
		case 5: copied[count-1].visits += 1
		}
		_, accepted, x, y := rebuild_with(&r, copied)
		testing.expectf(t, !accepted, "tamper %d accepted", kind)
		testing.expect(t, x.revision == 0 && y.revision == 0)
		free(x)
		free(y)
		delete(copied)
	}
}

@(test)
review_header_rejects_bad_bindings :: proc(t: ^testing.T) {
	r, ok := rig_new(t)
	if !ok {return}
	defer rig_free(&r)
	cases := [4]Review_Header{r.header, r.header, r.header, r.header}
	cases[0].steps = {1, 1, 3, 4}
	cases[1].max_visits = 5
	cases[2].contract = {}
	cases[3].steps = {0, 2, 3, 4}
	scratch := new(Review_Workspace)
	defer free(scratch)
	for h, i in cases {
		testing.expectf(t, !review_create(scratch, r.plan, h), "header %d accepted", i)
	}
}
