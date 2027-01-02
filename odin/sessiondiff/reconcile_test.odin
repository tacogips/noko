#+test
package sessiondiff

import "core:testing"
import fr "../flowrun"
import rs "../runstate"

// Wait, loss and reconciliation histories come from the production runstate
// transitions (prepare, record_loss, reconcile_failure). Nothing here builds
// an accepted record by hand. Hand-built records appear only as impossible
// suffixes that the fold must refuse.

QUESTION :: `{"format":"noko-local-v1","id":"wait","entryStepId":"start","nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each","nodeId":"ag"},{"id":"end","nodeId":"cp"}],"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],"concurrency":1,"question":{"item":1,"prompt":"Publish result?","response":"boolean"}}}}]}`

HEADER_DIGEST :: [32]u8{0 = 9}

rc_open :: proc(json: string, run_id: u64, v2: bool) -> (r: ^Run, ok: bool) {
	r = new(Run)
	plan, code := fr.plan_compile_durable(transmute([]u8)json, context.allocator)
	if code != .None || plan == nil {
		free(r)
		return nil, false
	}
	r.plan = plan
	r.header = rs.Header{identity = {run_id = run_id, definition = {0 = 1}, policy = {0 = 2}}, limit = 16, deadline_ms = 1000, stall_ms = 100}
	r.ws, r.scratch = new(rs.Workspace), new(rs.Workspace)
	created := rs.create_v2(r.ws, r.plan, r.header) if v2 else rs.create(r.ws, r.plan, r.header)
	if !created {
		run_close(r)
		return nil, false
	}
	return r, true
}

rc_step :: proc(r: ^Run, op: rs.Operation, key: rs.Key = {}, outcome := rs.Outcome.None, payload: string = "") -> rs.Status {
	return run_step(r, rs.Command{event = {op = op, key = key, outcome = outcome}, payload = transmute([]u8)payload})
}

rc_loss :: proc(r: ^Run, key: rs.Key) -> rs.Status {
	if r.n >= MAX_RECORDS {return .Invalid}
	r.now += 1
	d := rs.record_loss(r.ws, r.plan, r.header.identity, r.ws.revision, {now_ms = r.now}, key, r.scratch)
	if d.status != .Prepared {return d.status}
	r.records[r.n] = d.record
	r.n += 1
	r.ws, r.scratch = r.scratch, r.ws
	return .Prepared
}

// Reports the production verdict first so refusals stay observable.
rc_reconcile :: proc(r: ^Run) -> (rs.Verdict, rs.Status) {
	out: [4]rs.Pending
	count := rs.pending(r.ws, HEADER_DIGEST, out[:])
	if count == 0 {return .Not_Dispatched, .Invalid}
	ev := rs.Evidence{header_digest = HEADER_DIGEST, id = out[0].id, key = out[0].key, dispatch_revision = out[0].dispatch_revision}
	r.now += 1
	d, verdict := rs.reconcile_failure(r.ws, r.plan, r.header.identity, r.ws.revision, {now_ms = r.now}, ev, r.scratch)
	if verdict != .Accepted {return verdict, .Invalid}
	if d.status != .Prepared {return verdict, d.status}
	r.records[r.n] = d.record
	r.n += 1
	r.ws, r.scratch = r.scratch, r.ws
	return verdict, .Prepared
}

rc_fold :: proc(r: ^Run, f: ^Fold, n: int, v2: bool) -> bool {
	if !fold_init_contract(f, r.header, policy_of(r.header), v2) {return false}
	if !fold_step(f, 1, nil) {return false}
	for i in 0 ..< n {
		if !fold_step(f, u64(i) + 2, &r.records[i]) {return false}
	}
	return true
}

rc_project :: proc(r: ^Run, f: ^Fold, v2: bool) -> (^Projection, bool) {
	if !rc_fold(r, f, r.n, v2) {return nil, false}
	return fold_finish(f, r.ws.terminal, r.ws.revision)
}

// Every row must agree with the production workspace and its receipts.
rc_matches :: proc(t: ^testing.T, r: ^Run, p: ^Projection) {
	for a in r.ws.active[:r.ws.active_n] {
		row := p.rows[a.key.ticket.serial - 1]
		want := State.Reserved if a.phase == .Reserved else State.Dispatched
		testing.expect_value(t, row.state, want)
		testing.expect_value(t, row.attempt, a.key.attempt)
	}
	live := 0
	for i in 0 ..< int(p.row_count) {
		if p.rows[i].state == .Reserved || p.rows[i].state == .Dispatched {
			live += 1
		} else {
			testing.expect_value(t, p.rows[i].state, State(u8(r.ws.receipts[i].disposition) + 2))
		}
	}
	testing.expect_value(t, live, r.ws.active_n)
}

// Seed step done, then two concurrent items reserved and dispatched.
rc_two_dispatched :: proc(t: ^testing.T, r: ^Run) -> (a, b: rs.Key) {
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	seed := r.ws.active[0].key
	testing.expect_value(t, rc_step(r, .Dispatch, seed), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Complete, seed, .Success), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	a, b = r.ws.active[0].key, r.ws.active[1].key
	testing.expect_value(t, rc_step(r, .Dispatch, a), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Dispatch, b), rs.Status.Prepared)
	return
}

@(test)
loss_keeps_dispatch_live_then_reconcile_is_one_failure :: proc(t: ^testing.T) {
	r, ok := rc_open(FANOUT, 31, true)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	f := new(Fold)
	defer free(f)
	a, b := rc_two_dispatched(t, r)
	p, pok := rc_project(r, f, true)
	testing.expect(t, pok)
	if !pok {return}
	rc_matches(t, r, p)
	before := r.ws.active_n

	// Loss settles nothing, recycles nothing and keeps the sibling.
	testing.expect_value(t, rc_loss(r, a), rs.Status.Prepared)
	testing.expect_value(t, r.ws.active_n, before)
	p, pok = rc_project(r, f, true)
	testing.expect(t, pok)
	if !pok {return}
	rc_matches(t, r, p)
	testing.expect_value(t, p.rows[a.ticket.serial - 1].state, State.Dispatched)
	testing.expect_value(t, p.rows[a.ticket.serial - 1].attempt, a.attempt)
	testing.expect_value(t, p.rows[a.ticket.serial - 1].issuances, u32(1))
	testing.expect_value(t, p.rows[b.ticket.serial - 1].state, State.Dispatched)

	// Production refuses a repeat loss and any late reply for a lost effect.
	testing.expect_value(t, rc_loss(r, a), rs.Status.Stale)
	testing.expect_value(t, rc_step(r, .Progress, a), rs.Status.Stale)
	testing.expect_value(t, rc_step(r, .Complete, a, .Success), rs.Status.Stale)
	// Two unresolved dispatches never reconcile.
	_, status := rc_reconcile(r)
	testing.expect_value(t, status, rs.Status.Invalid)

	// The sibling settles independently and the lost row stays open.
	testing.expect_value(t, rc_step(r, .Complete, b, .Success), rs.Status.Prepared)
	p, pok = rc_project(r, f, true)
	testing.expect(t, pok)
	if !pok {return}
	rc_matches(t, r, p)
	testing.expect_value(t, p.rows[a.ticket.serial - 1].state, State.Dispatched)
	testing.expect_value(t, p.rows[b.ticket.serial - 1].state, State.Success)

	// One reconciliation: Failed, the lost dispatch Uncertain, no output.
	verdict, rstatus := rc_reconcile(r)
	testing.expect_value(t, verdict, rs.Verdict.Accepted)
	testing.expect_value(t, rstatus, rs.Status.Prepared)
	revision := r.ws.revision
	p, pok = rc_project(r, f, true)
	testing.expect(t, pok)
	if !pok {return}
	rc_matches(t, r, p)
	row := p.rows[a.ticket.serial - 1]
	testing.expect_value(t, row.state, State.Uncertain)
	testing.expect(t, row.output == rs.Ref{} && row.failure == .None)
	testing.expect_value(t, p.terminal.cause, rs.Cause.Failed)
	testing.expect_value(t, p.terminal.uncertain_count, u32(1))
	testing.expect(t, p.terminal.decisive.present && p.terminal.decisive == p.terminal.uncertain[0])
	testing.expect_value(t, p.terminal.decisive.attempt, a.attempt)
	testing.expect(t, p.terminal.sink == rs.Ref{})
	testing.expect_value(t, p.terminal.used, r.ws.terminal.used)
	testing.expect_value(t, p.terminal.highest_attempt, r.ws.terminal.highest_attempt)
	// Nothing follows a freeze and a second decision is refused.
	_, again := rc_reconcile(r)
	testing.expect_value(t, again, rs.Status.Invalid)
	testing.expect_value(t, r.ws.revision, revision)

	// Self diff is equal. The contract is part of the compared policy.
	rep, rok := compare(p, p, context.allocator)
	testing.expect(t, rok && rep.compatible && rep.equal && len(rep.entries) == 0)
	report_release(&rep, context.allocator)
	other := new(Projection)
	defer free(other)
	other^ = p^
	other.policy.v2 = false
	rep, rok = compare(p, other, context.allocator)
	testing.expect(t, rok && rep.policy_changed && !rep.equal)
	report_release(&rep, context.allocator)

	// A version one fold never accepts these tags, whatever the content.
	testing.expect(t, !rc_fold(r, f, r.n, false))
}

@(test)
reconcile_closes_reserved_siblings_unlaunched_without_loss :: proc(t: ^testing.T) {
	r, ok := rc_open(FANOUT, 32, true)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	f := new(Fold)
	defer free(f)
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	seed := r.ws.active[0].key
	testing.expect_value(t, rc_step(r, .Dispatch, seed), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Complete, seed, .Success), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	a, b := r.ws.active[0].key, r.ws.active[1].key
	testing.expect_value(t, rc_step(r, .Dispatch, a), rs.Status.Prepared)
	_, status := rc_reconcile(r)
	testing.expect_value(t, status, rs.Status.Prepared)
	p, pok := rc_project(r, f, true)
	testing.expect(t, pok)
	if !pok {return}
	rc_matches(t, r, p)
	testing.expect_value(t, p.rows[a.ticket.serial - 1].state, State.Uncertain)
	testing.expect_value(t, p.rows[b.ticket.serial - 1].state, State.Unlaunched)
	testing.expect_value(t, p.rows[seed.ticket.serial - 1].state, State.Success)
	testing.expect_value(t, p.terminal.cause, rs.Cause.Failed)
	testing.expect_value(t, p.terminal.uncertain_count, u32(1))
}

@(test)
sibling_may_complete_before_loss :: proc(t: ^testing.T) {
	r, ok := rc_open(FANOUT, 33, true)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	f := new(Fold)
	defer free(f)
	a, b := rc_two_dispatched(t, r)
	testing.expect_value(t, rc_step(r, .Complete, b, .Success), rs.Status.Prepared)
	testing.expect_value(t, rc_loss(r, a), rs.Status.Prepared)
	p, pok := rc_project(r, f, true)
	testing.expect(t, pok)
	if !pok {return}
	rc_matches(t, r, p)
	_, status := rc_reconcile(r)
	testing.expect_value(t, status, rs.Status.Prepared)
	p, pok = rc_project(r, f, true)
	testing.expect(t, pok && p.terminal.cause == .Failed && p.rows[a.ticket.serial - 1].state == .Uncertain)
}

// Fold the first n records, then try one impossible next record.
rc_suffix_refused :: proc(t: ^testing.T, r: ^Run, n: int, next: rs.Record, name: string) {
	rec := next
	f := new(Fold)
	defer free(f)
	testing.expectf(t, rc_fold(r, f, n, true), "%s: prefix refused", name)
	testing.expectf(t, !fold_step(f, u64(n) + 2, &rec), "%s accepted", name)
	// A refused step poisons the fold for good, even for the real next record.
	if n < r.n {
		testing.expectf(t, !fold_step(f, u64(n) + 2, &r.records[n]), "%s: poisoned fold advanced", name)
	}
	_, finished := fold_finish(f, r.ws.terminal, r.ws.revision)
	testing.expectf(t, !finished, "%s: poisoned fold published", name)
}

@(test)
fold_refuses_impossible_histories_after_loss :: proc(t: ^testing.T) {
	r, ok := rc_open(FANOUT, 34, true)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	a, b := rc_two_dispatched(t, r)
	testing.expect_value(t, rc_loss(r, a), rs.Status.Prepared)
	n := r.n
	rev := u64(n) + 1
	base := rs.Record{identity = r.header.identity, expected = rev, revision = rev + 1, now_ms = r.now + 1}

	progress := base
	progress.event = {op = .Progress, key = a}
	rc_suffix_refused(t, r, n, progress, "late progress")

	complete := base
	complete.event = {op = .Complete, key = a, outcome = .Success}
	complete.closed_count = 1
	complete.closed[0] = rs.Receipt{ticket = a.ticket, attempt = a.attempt, revision = rev + 1, disposition = .Success,
		output = rs.Ref{size = 1, hash = {0 = 1}}}
	rc_suffix_refused(t, r, n, complete, "late completion")

	// Terminal settlements of the lost dispatch are as impossible as live ones.
	terminal_cases := [?]struct{outcome: rs.Outcome, cause: rs.Cause, disposition: rs.Disposition, name: string}{
		{.Success, .Succeeded, .Success, "terminal late success"},
		{.Failed, .Failed, .Failure, "terminal late failure"},
		{.Lost, .Ambiguous, .Uncertain, "terminal late ambiguity"},
	}
	for c in terminal_cases {
		term := base
		term.event = {op = .Complete, key = a, outcome = c.outcome}
		term.closed_count = 1
		term.closed[0] = rs.Receipt{ticket = a.ticket, attempt = a.attempt, revision = rev + 1, disposition = c.disposition,
			output = rs.Ref{size = 1, hash = {0 = 1}}}
		term.terminal.cause = c.cause
		rc_suffix_refused(t, r, n, term, c.name)
	}
	late_terminal_progress := base
	late_terminal_progress.event = {op = .Progress, key = a}
	late_terminal_progress.terminal.cause = .Failed
	rc_suffix_refused(t, r, n, late_terminal_progress, "terminal late progress")

	again := base
	again.event = {op = .Loss, key = a, outcome = .Lost}
	rc_suffix_refused(t, r, n, again, "repeat loss")

	recycle := base
	recycle.event = {op = .Recover}
	recycle.issued_count = 2
	recycle.issued[0] = rs.Key{identity = r.header.identity, ticket = a.ticket, attempt = r.ws.highest_attempt + 1}
	recycle.issued[1] = rs.Key{identity = r.header.identity, ticket = b.ticket, attempt = r.ws.highest_attempt + 2}
	rc_suffix_refused(t, r, n, recycle, "recycled lost dispatch")

	reserved := base
	reserved.event = {op = .Loss, key = rs.Key{identity = r.header.identity, ticket = a.ticket, attempt = a.attempt + 100}, outcome = .Lost}
	rc_suffix_refused(t, r, n, reserved, "loss of an unknown attempt")
}

@(test)
fold_refuses_every_tampered_loss_and_reconcile_field :: proc(t: ^testing.T) {
	r, ok := rc_open(FANOUT, 35, true)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	f := new(Fold)
	defer free(f)
	a, b := rc_two_dispatched(t, r)
	testing.expect_value(t, rc_loss(r, a), rs.Status.Prepared)
	loss_at := r.n - 1
	testing.expect_value(t, rc_step(r, .Complete, b, .Success), rs.Status.Prepared)
	_, status := rc_reconcile(r)
	testing.expect_value(t, status, rs.Status.Prepared)
	reconcile_at := r.n - 1
	_, good := rc_project(r, f, true)
	testing.expect(t, good)

	check :: proc(t: ^testing.T, r: ^Run, f: ^Fold, index: int, saved: rs.Record, name: string) {
		testing.expectf(t, !rc_fold(r, f, r.n, true), "record %d accepted after %s", index + 2, name)
		_, finished := fold_finish(f, r.ws.terminal, r.ws.revision)
		testing.expectf(t, !finished, "%s published", name)
		r.records[index] = saved
	}

	saved := r.records[loss_at]
	r.records[loss_at].event.key.attempt += 1
	check(t, r, f, loss_at, saved, "loss attempt")
	r.records[loss_at].event.key = b
	check(t, r, f, loss_at, saved, "loss of the sibling")
	r.records[loss_at].event.key = {}
	check(t, r, f, loss_at, saved, "loss without key")
	r.records[loss_at].event.outcome = .Failed
	check(t, r, f, loss_at, saved, "loss outcome")
	r.records[loss_at].event.reason = .Cancel
	check(t, r, f, loss_at, saved, "loss reason")
	r.records[loss_at].issued_count = 1
	check(t, r, f, loss_at, saved, "loss issue")
	r.records[loss_at].closed_count = 1
	check(t, r, f, loss_at, saved, "loss closure")
	r.records[loss_at].terminal.cause = .Failed
	check(t, r, f, loss_at, saved, "loss terminal")
	r.records[loss_at].event.op = .Poll
	check(t, r, f, loss_at, saved, "loss op")

	saved = r.records[reconcile_at]
	r.records[reconcile_at].event.key.attempt += 1
	check(t, r, f, reconcile_at, saved, "reconcile attempt")
	r.records[reconcile_at].event.key = b
	check(t, r, f, reconcile_at, saved, "reconcile of a closed sibling")
	r.records[reconcile_at].event.outcome = .Lost
	check(t, r, f, reconcile_at, saved, "reconcile outcome")
	r.records[reconcile_at].event.outcome = .None
	check(t, r, f, reconcile_at, saved, "reconcile without outcome")
	r.records[reconcile_at].event.reason = .Cancel
	check(t, r, f, reconcile_at, saved, "reconcile reason")
	r.records[reconcile_at].terminal.decisive = {}
	check(t, r, f, reconcile_at, saved, "reconcile decisive")
	r.records[reconcile_at].terminal.decisive = b
	check(t, r, f, reconcile_at, saved, "reconcile substituted decisive")
	r.records[reconcile_at].terminal.uncertain_count = 0
	check(t, r, f, reconcile_at, saved, "reconcile uncertain count")
	r.records[reconcile_at].terminal.uncertain[0] = b
	check(t, r, f, reconcile_at, saved, "reconcile uncertain key")
	r.records[reconcile_at].terminal.uncertain[1] = a
	check(t, r, f, reconcile_at, saved, "reconcile extra uncertain key")
	r.records[reconcile_at].terminal.sink.size = 1
	check(t, r, f, reconcile_at, saved, "reconcile sink")
	r.records[reconcile_at].terminal.cause = .Internal
	check(t, r, f, reconcile_at, saved, "reconcile cause")
	r.records[reconcile_at].terminal.used += 1
	check(t, r, f, reconcile_at, saved, "reconcile used")
	r.records[reconcile_at].terminal.highest_attempt += 1
	check(t, r, f, reconcile_at, saved, "reconcile highest")
	r.records[reconcile_at].closed_count = 0
	check(t, r, f, reconcile_at, saved, "reconcile closure missing")
	for i in 0 ..< int(saved.closed_count) {
		if saved.closed[i].disposition == .Uncertain {
			r.records[reconcile_at].closed[i].disposition = .Failure
			check(t, r, f, reconcile_at, saved, "reconcile as failure receipt")
			r.records[reconcile_at].closed[i].disposition = .Unlaunched
			check(t, r, f, reconcile_at, saved, "reconcile as unlaunched")
			r.records[reconcile_at].closed[i].failure = .Failed
			check(t, r, f, reconcile_at, saved, "reconcile receipt failure")
			r.records[reconcile_at].closed[i].output = rs.Ref{size = 1, hash = {0 = 1}}
			check(t, r, f, reconcile_at, saved, "reconcile receipt output")
		}
	}

	// Pristine records still fold, and any suffix after the freeze is refused.
	_, good = rc_project(r, f, true)
	testing.expect(t, good)
	extra := rs.Record{identity = r.header.identity, expected = r.ws.revision, revision = r.ws.revision + 1, event = {op = .Reserve}}
	testing.expect(t, !fold_step(f, r.ws.revision + 1, &extra))
}

@(test)
version_one_history_with_park_and_answer_is_unchanged :: proc(t: ^testing.T) {
	r, ok := rc_open(QUESTION, 36, false)
	testing.expect(t, ok)
	if !ok {return}
	defer run_close(r)
	f := new(Fold)
	defer free(f)
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	seed := r.ws.active[0].key
	testing.expect_value(t, rc_step(r, .Dispatch, seed), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Complete, seed, .Success), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	left := r.ws.active[0].key
	testing.expect_value(t, rc_step(r, .Dispatch, left), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Complete, left, .Success, "L"), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Reserve), rs.Status.Prepared)
	asked := r.ws.active[0].key
	testing.expect_value(t, rc_step(r, .Dispatch, asked), rs.Status.Stale)
	testing.expect_value(t, rc_step(r, .Park, asked), rs.Status.Prepared)
	p, pok := rc_project(r, f, false)
	testing.expect(t, pok)
	if !pok {return}
	rc_matches(t, r, p)
	testing.expect_value(t, p.rows[asked.ticket.serial - 1].state, State.Reserved)
	// Pending excludes dispatch and a repeated park.
	testing.expect_value(t, rc_step(r, .Park, asked), rs.Status.Stale)
	testing.expect_value(t, rc_step(r, .Answer_True, asked), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Answer_True, asked), rs.Status.Stale)
	p, pok = rc_project(r, f, false)
	testing.expect(t, pok)
	if !pok {return}
	testing.expect_value(t, p.rows[asked.ticket.serial - 1].state, State.Reserved)
	testing.expect_value(t, rc_step(r, .Dispatch, asked), rs.Status.Prepared)
	testing.expect_value(t, rc_step(r, .Complete, asked, .Success, "R"), rs.Status.Prepared)
	run_drive(r, .Sequential, MAX_RECORDS)
	p, pok = rc_project(r, f, false)
	testing.expect(t, pok)
	if !pok {return}
	testing.expect_value(t, p.terminal.cause, rs.Cause.Succeeded)
	testing.expect(t, !p.policy.v2)

	// Reconcile and Loss tags never enter a version one history, and an
	// answer without its park is impossible.
	f2 := new(Fold)
	defer free(f2)
	testing.expect(t, fold_init(f2, r.header, policy_of(r.header)))
	testing.expect(t, fold_step(f2, 1, nil))
	forged := rs.Record{identity = r.header.identity, expected = 1, revision = 2, event = {op = .Answer_True, key = seed}}
	testing.expect(t, !fold_step(f2, 2, &forged))
	f3 := new(Fold)
	defer free(f3)
	testing.expect(t, fold_init(f3, r.header, policy_of(r.header)))
	testing.expect(t, fold_step(f3, 1, nil))
	forged = rs.Record{identity = r.header.identity, expected = 1, revision = 2, event = {op = .Loss, key = seed, outcome = .Lost}}
	testing.expect(t, !fold_step(f3, 2, &forged))
	f4 := new(Fold)
	defer free(f4)
	testing.expect(t, fold_init(f4, r.header, policy_of(r.header)))
	testing.expect(t, fold_step(f4, 1, nil))
	forged = rs.Record{identity = r.header.identity, expected = 1, revision = 2, event = {op = .Reconcile, key = seed, outcome = .Failed}}
	testing.expect(t, !fold_step(f4, 2, &forged))
}
