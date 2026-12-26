#+test
package runstate

import "core:testing"
import fc "../flowcore"
import rp "../reviewpersist"

PR_AGENT :: `{"format":"noko-local-v1","id":"repair","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

PR_WAVE :: `{"format":"noko-local-v1","id":"wave","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"},{"id":"cp","kind":"pass"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"},{"id":"end","nodeId":"cp"}],
"transitions":[{"fromStepId":"start","target":{"kind":"fanout","targetStepId":"work",
"joinStepId":"end","fanoutDecl":{"items":["a","b"],"concurrency":1}}}]}`

@(private = "file")
pr_header :: proc(monitored := true, prompt_retry := true) -> Header {
	return Header{
		identity = {run_id = 31, definition = {0 = 5}, policy = {0 = 6}},
		limit = 4, deadline_ms = 100000, stall_ms = 10, monitored = monitored, prompt_retry = prompt_retry,
	}
}

@(private = "file")
Pr :: struct {
	plan: ^fc.Plan,
	h: Header,
	cur, scr, saved: ^Workspace,
	journal: Journal,
}

@(private = "file")
pr_open :: proc(t: ^testing.T, h: Header, json: string = PR_AGENT) -> (p: ^Pr, ok: bool) {
	plan, code := fc.plan_compile(transmute([]u8)json, context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return nil, false}
	p = new(Pr)
	p^ = {plan = plan, h = h, cur = new(Workspace), scr = new(Workspace), saved = new(Workspace)}
	if !testing.expect(t, create(p.cur, plan, h)) {pr_close(p); return nil, false}
	return p, true
}

@(private = "file")
pr_close :: proc(p: ^Pr) {
	free(p.cur)
	free(p.scr)
	free(p.saved)
	fc.plan_release(&p.plan)
	free(p)
}

// Commit every prepared record to the journal. Anything else must leave the
// head untouched.
@(private = "file")
pr_step :: proc(t: ^testing.T, p: ^Pr, now: u64, event: Event, cancel := false, payload := "") -> Decision {
	p.saved^ = p.cur^
	c := Command{event = event, payload = transmute([]u8)payload}
	d := prepare(p.cur, p.plan, p.h.identity, p.cur.revision, {now_ms = now, cancel = cancel}, c, p.scr)
	if d.status == .Prepared {
		p.journal.records[p.journal.n] = d.record
		p.journal.bytes[p.journal.n] = payload
		p.journal.n += 1
		p.cur, p.scr = p.scr, p.cur
	} else {
		testing.expect(t, p.cur^ == p.saved^ && d.record == Record{})
	}
	return d
}

@(private = "file")
pr_status :: proc(t: ^testing.T, p: ^Pr, now: u64, event: Event, want: Status, loc := #caller_location) {
	d := pr_step(t, p, now, event)
	testing.expect_value(t, d.status, want, loc = loc)
}

// Reserve and dispatch the next ticket of any plan.
@(private = "file")
pr_launch :: proc(t: ^testing.T, p: ^Pr) -> (key: Key, ok: bool) {
	r := pr_step(t, p, 2, {op = .Reserve})
	if !testing.expect_value(t, r.status, Status.Prepared) {return {}, false}
	key = r.record.issued[0]
	d := pr_step(t, p, 2, {op = .Dispatch, key = key})
	return key, testing.expect_value(t, d.status, Status.Prepared)
}

// An agent cannot be the entry step, so settle the literal seed first.
@(private = "file")
pr_seeded :: proc(t: ^testing.T, p: ^Pr) -> bool {
	seed := pr_launch(t, p) or_return
	d := pr_step(t, p, 2, {op = .Complete, key = seed, outcome = .Success})
	return testing.expect_value(t, d.status, Status.Prepared)
}

// Reserve and dispatch the sole agent attempt.
@(private = "file")
pr_dispatched :: proc(t: ^testing.T, p: ^Pr) -> (key: Key, ok: bool) {
	pr_seeded(t, p) or_return
	return pr_launch(t, p)
}

@(private = "file")
pr_parked :: proc(t: ^testing.T, p: ^Pr) -> (key: Key, ok: bool) {
	key = pr_dispatched(t, p) or_return
	d := pr_step(t, p, 3, {op = .Prompt_Reject, key = key})
	return key, testing.expect_value(t, d.status, Status.Prepared)
}

@(private = "file")
pr_rebuilds :: proc(t: ^testing.T, p: ^Pr) {
	a, b := new(Workspace), new(Workspace)
	defer free(a)
	defer free(b)
	p.journal.cursor = 0
	head, ok := rebuild(a, b, p.plan, p.h, p.h.identity, p.cur.revision, read_next, &p.journal)
	testing.expect(t, ok && head != nil && head^ == p.cur^)
}

@(test)
test_prompt_retry_reserves_once_and_completes :: proc(t: ^testing.T) {
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	old, parked := pr_parked(t, p)
	if !parked {return}
	view, seen := prompt_view(p.cur)
	testing.expect(t, seen && view.phase == .Parked && view.parent == old && view.successor == Key{} && view.parked_revision == 7)
	testing.expect(t, p.cur.active_n == 1 && p.cur.active[0].phase == .Rejected && p.cur.terminal.cause == .None)
	pr_rebuilds(t, p)

	r := pr_step(t, p, 4, {op = .Prompt_Retry, key = old})
	if !testing.expect_value(t, r.status, Status.Prepared) {return}
	fresh := r.record.issued[0]
	testing.expect(t, r.record.issued_count == 1 && r.record.closed_count == 0)
	testing.expect(t, fresh.ticket == old.ticket && fresh.identity == old.identity && fresh.attempt == old.attempt + 1)
	testing.expect(t, p.cur.scheduler.used == 2 && p.cur.highest_attempt == 3)
	_, input, eligible := reservation_input(p.cur, p.plan, fresh)
	testing.expect(t, eligible && input == "go")
	_, _, stale_eligible := reservation_input(p.cur, p.plan, old)
	testing.expect(t, !stale_eligible)
	view, seen = prompt_view(p.cur)
	testing.expect(t, seen && view.phase == .Retried && view.parent == old && view.successor == fresh && view.retried_revision == 8)

	// The original key stays fenced and no second reservation exists.
	for event in ([]Event{
		{op = .Dispatch, key = old}, {op = .Progress, key = old},
		{op = .Complete, key = old, outcome = .Success}, {op = .Prompt_Reject, key = old},
		{op = .Prompt_Retry, key = old}, {op = .Prompt_Retry, key = fresh},
		{op = .Prompt_Reject, key = fresh},
	}) {
		pr_status(t, p, 5, event, .Stale)
	}
	pr_status(t, p, 5, {op = .Dispatch, key = fresh}, .Prepared)
	// A second rejection cannot park: it settles through Complete.
	pr_status(t, p, 6, {op = .Prompt_Reject, key = fresh}, .Stale)
	done := pr_step(t, p, 7, {op = .Complete, key = fresh, outcome = .Success}, false, "answer")
	testing.expect_value(t, done.status, Status.Prepared)
	testing.expect_value(t, p.cur.terminal.cause, Cause.Succeeded)
	receipt_row, found := receipt(p.cur, fresh.ticket)
	testing.expect(t, found && receipt_row.attempt == fresh.attempt && receipt_row.disposition == .Success)
	view, seen = prompt_view(p.cur)
	testing.expect(t, seen && view.parent == old && view.successor == fresh)
	pr_status(t, p, 8, {op = .Prompt_Retry, key = old}, .Frozen)
	pr_rebuilds(t, p)
}

@(test)
test_prompt_retry_successor_failure_settles_once :: proc(t: ^testing.T) {
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	old, parked := pr_parked(t, p)
	if !parked {return}
	r := pr_step(t, p, 4, {op = .Prompt_Retry, key = old})
	fresh := r.record.issued[0]
	pr_status(t, p, 5, {op = .Dispatch, key = fresh}, .Prepared)
	pr_status(t, p, 6, {op = .Complete, key = fresh, outcome = .Failed}, .Prepared)
	testing.expect_value(t, p.cur.terminal.cause, Cause.Failed)
	testing.expect_value(t, p.cur.terminal.uncertain_count, u32(0))
	pr_status(t, p, 7, {op = .Prompt_Reject, key = fresh}, .Frozen)
	pr_rebuilds(t, p)
}

@(test)
test_prompt_retry_needs_the_opt_in_header :: proc(t: ^testing.T) {
	testing.expect(t, header_valid(pr_header()))
	testing.expect(t, !header_valid(pr_header(false, true)))
	for monitored in ([2]bool{false, true}) {
		p, ok := pr_open(t, pr_header(monitored, false))
		if !ok {return}
		defer pr_close(p)
		key, live := pr_dispatched(t, p)
		if !live {return}
		pr_status(t, p, 3, {op = .Prompt_Reject, key = key}, .Invalid)
		pr_status(t, p, 3, {op = .Prompt_Retry, key = key}, .Invalid)
		_, seen := prompt_view(p.cur)
		testing.expect(t, !seen)
	}
	// The opt-in never widens stall replacement.
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	key, live := pr_dispatched(t, p)
	if !live {return}
	pr_status(t, p, 500, {op = .Replace_Reserve, key = key}, .Invalid)
	pr_status(t, p, 500, {op = .Poll}, .Idle)
}

@(test)
test_prompt_retry_denies_wrong_parent_phase_and_fields :: proc(t: ^testing.T) {
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	if !pr_seeded(t, p) {return}
	r := pr_step(t, p, 2, {op = .Reserve})
	key := r.record.issued[0]
	// A reservation was never issued, so there is nothing to reject.
	pr_status(t, p, 2, {op = .Prompt_Reject, key = key}, .Stale)
	pr_status(t, p, 2, {op = .Prompt_Retry, key = key}, .Stale)
	pr_status(t, p, 2, {op = .Dispatch, key = key}, .Prepared)
	pr_status(t, p, 3, {op = .Prompt_Retry, key = key}, .Stale)

	wrong := [4]Key{key, key, key, {}}
	wrong[0].attempt += 1
	wrong[1].ticket.serial += 1
	wrong[2].identity.policy[0] += 1
	for other in wrong {
		pr_status(t, p, 3, {op = .Prompt_Reject, key = other}, .Stale)
	}
	bad := [3]Event{
		{op = .Prompt_Reject, key = key, outcome = .Failed},
		{op = .Prompt_Reject, key = key, reason = .Cancel},
		{op = .Prompt_Retry, key = key, outcome = .Success},
	}
	for event in bad {
		pr_status(t, p, 3, event, .Invalid)
	}
	pr_status(t, p, 3, {op = .Prompt_Reject, key = key}, .Prepared)
	for other in wrong {
		pr_status(t, p, 4, {op = .Prompt_Retry, key = other}, .Stale)
	}
	d := pr_step(t, p, 4, {op = .Prompt_Retry, key = key}, false, "text")
	testing.expect_value(t, d.status, Status.Invalid)
}

@(test)
test_prompt_parked_ticket_has_no_right :: proc(t: ^testing.T) {
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	key, parked := pr_parked(t, p)
	if !parked {return}
	_, _, eligible := reservation_input(p.cur, p.plan, key)
	testing.expect(t, !eligible)
	for event in ([]Event{
		{op = .Dispatch, key = key}, {op = .Progress, key = key},
		{op = .Complete, key = key, outcome = .Success}, {op = .Complete, key = key, outcome = .Failed},
		{op = .Replace_Reserve, key = key}, {op = .Park, key = key}, {op = .Prompt_Reject, key = key},
	}) {
		d := pr_step(t, p, 4, event)
		want := Status.Invalid if event.op == .Replace_Reserve else Status.Stale
		testing.expect_value(t, d.status, want)
	}
	// No second ticket, no takeover rotation and no stall freeze.
	pr_status(t, p, 4, {op = .Reserve}, .Idle)
	pr_status(t, p, 500, {op = .Poll}, .Idle)
	pr_status(t, p, 500, {op = .Recover}, .Idle)
	testing.expect(t, p.cur.highest_attempt == 2 && p.cur.revision == 7)
}

@(test)
test_prompt_parked_preemption_stops_without_a_successor :: proc(t: ^testing.T) {
	Case :: struct {
		event: Event,
		now: u64,
		cancel: bool,
		cause: Cause,
	}
	cases := [6]Case{
		{{op = .Prompt_Retry}, 4, true, .Cancelled},
		{{op = .Prompt_Retry}, 100000, false, .Timeout},
		{{op = .Stop, reason = .Cancel}, 4, false, .Cancelled},
		{{op = .Stop, reason = .Internal}, 4, false, .Internal},
		{{op = .Stop, reason = .Out_Of_Memory}, 4, false, .Out_Of_Memory},
		{{op = .Stop, reason = .Clock_Lost}, 4, false, .Timeout},
	}
	for c in cases {
		p, ok := pr_open(t, pr_header())
		if !ok {return}
		defer pr_close(p)
		key, parked := pr_parked(t, p)
		if !parked {return}
		event := c.event
		if event.op == .Prompt_Retry {event.key = key}
		d := pr_step(t, p, c.now, event, c.cancel)
		testing.expect_value(t, d.status, Status.Prepared)
		testing.expect(t, d.record.issued_count == 0 && d.record.closed_count == 1)
		testing.expect(t, d.record.closed[0].disposition == .Failure && d.record.closed[0].failure == .Failed)
		testing.expect_value(t, p.cur.terminal.cause, c.cause)
		testing.expect(t, p.cur.terminal.uncertain_count == 0 && p.cur.active_n == 0 && p.cur.highest_attempt == 2)
		pr_status(t, p, c.now, {op = .Prompt_Retry, key = key}, .Frozen)
		pr_rebuilds(t, p)
	}
}

// A rejection that arrives with cancellation or at the deadline never parks:
// the dispatched effect stays uncertain and nothing can be reserved.
@(test)
test_prompt_reject_preempted_stays_uncertain :: proc(t: ^testing.T) {
	Case :: struct {
		now: u64,
		cancel: bool,
		cause: Cause,
	}
	for c in ([2]Case{{3, true, .Cancelled}, {100000, false, .Timeout}}) {
		p, ok := pr_open(t, pr_header())
		if !ok {return}
		defer pr_close(p)
		key, live := pr_dispatched(t, p)
		if !live {return}
		d := pr_step(t, p, c.now, {op = .Prompt_Reject, key = key}, c.cancel)
		testing.expect_value(t, d.status, Status.Prepared)
		testing.expect(t, d.record.event.op != .Prompt_Reject && d.record.issued_count == 0)
		testing.expect(t, d.record.closed_count == 1 && d.record.closed[0].disposition == .Uncertain)
		testing.expect_value(t, p.cur.terminal.cause, c.cause)
		testing.expect_value(t, p.cur.terminal.uncertain_count, u32(1))
		_, seen := prompt_view(p.cur)
		testing.expect(t, !seen)
		pr_status(t, p, c.now, {op = .Prompt_Retry, key = key}, .Frozen)
		pr_rebuilds(t, p)
	}
}

// Stale heads and wrong successor keys are denied. A stop after the successor
// was dispatched reports exactly that attempt as uncertain.
@(test)
test_prompt_retry_successor_fences_keys_and_stale_heads :: proc(t: ^testing.T) {
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	old, parked := pr_parked(t, p)
	if !parked {return}

	other := p.h.identity
	other.run_id += 1
	retry := Command{event = {op = .Prompt_Retry, key = old}}
	stale := prepare(p.cur, p.plan, p.h.identity, p.cur.revision - 1, {now_ms = 4}, retry, p.scr)
	testing.expect(t, stale.status == .Rejected_Revision && stale.record == Record{})
	wrong_run := prepare(p.cur, p.plan, other, p.cur.revision, {now_ms = 4}, retry, p.scr)
	testing.expect(t, wrong_run.status == .Rejected_Identity && wrong_run.record == Record{})
	before := p.cur.revision
	r := pr_step(t, p, 4, {op = .Prompt_Retry, key = old})
	if !testing.expect_value(t, r.status, Status.Prepared) {return}
	fresh := r.record.issued[0]
	// The duplicate of the committed request carries the consumed head.
	again := prepare(p.cur, p.plan, p.h.identity, before, {now_ms = 4}, retry, p.scr)
	testing.expect(t, again.status == .Rejected_Revision && again.record == Record{})

	wrong := [3]Key{fresh, fresh, fresh}
	wrong[0].attempt += 1
	wrong[1].ticket.serial += 1
	wrong[2].identity.policy[0] += 1
	for key in wrong {
		pr_status(t, p, 5, {op = .Dispatch, key = key}, .Stale)
	}
	pr_status(t, p, 5, {op = .Dispatch, key = fresh}, .Prepared)
	for key in wrong {
		pr_status(t, p, 6, {op = .Complete, key = key, outcome = .Success}, .Stale)
	}
	pr_status(t, p, 6, {op = .Progress, key = fresh}, .Prepared)

	d := pr_step(t, p, 7, {op = .Stop, reason = .Cancel})
	testing.expect_value(t, d.status, Status.Prepared)
	testing.expect(t, d.record.closed_count == 1 && d.record.closed[0].disposition == .Uncertain)
	testing.expect_value(t, p.cur.terminal.cause, Cause.Cancelled)
	testing.expect(t, p.cur.terminal.uncertain_count == 1 && p.cur.terminal.uncertain[0] == fresh)
	view, seen := prompt_view(p.cur)
	testing.expect(t, seen && view.parent == old && view.successor == fresh)
	pr_rebuilds(t, p)
}

@(test)
test_prompt_retry_crash_never_mints_another_attempt :: proc(t: ^testing.T) {
	// Lost before the rejection was committed: the dispatch is uncertain.
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	_, live := pr_dispatched(t, p)
	if !live {return}
	pr_status(t, p, 3, {op = .Recover}, .Prepared)
	testing.expect_value(t, p.cur.terminal.cause, Cause.Ambiguous)

	// Lost after the reservation: it stays spent and blocked until a stop.
	q, ok2 := pr_open(t, pr_header())
	if !ok2 {return}
	defer pr_close(q)
	old, parked := pr_parked(t, q)
	if !parked {return}
	r := pr_step(t, q, 4, {op = .Prompt_Retry, key = old})
	fresh := r.record.issued[0]
	pr_status(t, q, 5, {op = .Recover}, .Idle)
	testing.expect(t, q.cur.highest_attempt == 3 && q.cur.active[0].key == fresh)
	pr_status(t, q, 6, {op = .Stop, reason = .Cancel}, .Prepared)
	testing.expect_value(t, q.cur.terminal.cause, Cause.Cancelled)
	testing.expect_value(t, q.cur.terminal.uncertain_count, u32(0))

	// Lost after the successor dispatch: unknown, never replayed.
	s, ok3 := pr_open(t, pr_header())
	if !ok3 {return}
	defer pr_close(s)
	key, held := pr_parked(t, s)
	if !held {return}
	rr := pr_step(t, s, 4, {op = .Prompt_Retry, key = key})
	pr_status(t, s, 5, {op = .Dispatch, key = rr.record.issued[0]}, .Prepared)
	pr_status(t, s, 6, {op = .Recover}, .Prepared)
	testing.expect(t, s.cur.terminal.cause == .Ambiguous && s.cur.terminal.uncertain_count == 1)
	pr_rebuilds(t, s)
}

@(test)
test_prompt_retry_keeps_settlement_room_and_attempt_bound :: proc(t: ^testing.T) {
	// The reservation, its dispatch and its settlement must all fit.
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	key, parked := pr_parked(t, p)
	if !parked {return}
	p.cur.revision = MAX_REVISION - 2
	pr_status(t, p, 4, {op = .Prompt_Retry, key = key}, .Idle)
	p.cur.revision = MAX_REVISION - 3
	r := pr_step(t, p, 4, {op = .Prompt_Retry, key = key})
	if !testing.expect_value(t, r.status, Status.Prepared) {return}
	fresh := r.record.issued[0]
	pr_status(t, p, 5, {op = .Dispatch, key = fresh}, .Prepared)
	done := pr_step(t, p, 6, {op = .Complete, key = fresh, outcome = .Success}, false, "ok")
	testing.expect_value(t, done.status, Status.Prepared)
	testing.expect(t, p.cur.terminal.cause == .Succeeded && p.cur.revision == MAX_REVISION)

	q, ok2 := pr_open(t, pr_header())
	if !ok2 {return}
	defer pr_close(q)
	held, live := pr_parked(t, q)
	if !live {return}
	// The parked attempt number is older than the bound that is already spent.
	q.cur.revision = 100
	q.cur.highest_attempt = u64(q.h.limit) + MAX_REPLACEMENTS
	pr_status(t, q, 4, {op = .Prompt_Retry, key = held}, .Idle)
}

@(test)
test_prompt_reject_needs_the_sole_root_agent :: proc(t: ^testing.T) {
	p, ok := pr_open(t, pr_header(), RP_JSON)
	if !ok {return}
	defer pr_close(p)
	key, live := pr_launch(t, p)
	if !live {return}
	pr_status(t, p, 3, {op = .Prompt_Reject, key = key}, .Stale)

	q, ok2 := pr_open(t, pr_header(), PR_WAVE)
	if !ok2 {return}
	defer pr_close(q)
	seed, sent := pr_launch(t, q)
	if !sent {return}
	pr_status(t, q, 3, {op = .Complete, key = seed, outcome = .Success}, .Prepared)
	w := pr_step(t, q, 4, {op = .Reserve})
	worker := w.record.issued[0]
	testing.expect(t, worker.ticket.wave != 0)
	pr_status(t, q, 5, {op = .Dispatch, key = worker}, .Prepared)
	pr_status(t, q, 6, {op = .Prompt_Reject, key = worker}, .Stale)
}

@(test)
test_prompt_retry_replay_rejects_tampering_and_old_modes :: proc(t: ^testing.T) {
	p, ok := pr_open(t, pr_header())
	if !ok {return}
	defer pr_close(p)
	key, parked := pr_parked(t, p)
	if !parked {return}
	pr_status(t, p, 4, {op = .Prompt_Retry, key = key}, .Prepared)
	pr_rebuilds(t, p)
	a, b := new(Workspace), new(Workspace)
	defer free(a)
	defer free(b)
	good := p.journal
	for monitored in ([2]bool{false, true}) {
		p.journal.cursor = 0
		old := pr_header(monitored, false)
		_, accepted := rebuild(a, b, p.plan, old, old.identity, p.cur.revision, read_next, &p.journal)
		testing.expectf(t, !accepted, "legacy header monitored=%v", monitored)
	}
	// Records 5 and 6 are the rejection and the reservation.
	testing.expect_value(t, good.n, 7)
	for field in 0..<6 {
		p.journal = good
		p.journal.cursor = 0
		switch field {
		case 0: p.journal.records[5].event.op = .Prompt_Retry
		case 1: p.journal.records[5].event.key.attempt += 1
		case 2: p.journal.records[6].issued[0].attempt += 1
		case 3: p.journal.records[6].issued[0].ticket.serial += 1
		case 4: p.journal.records[6].event.key.attempt += 1
		case 5: p.journal.records[6].event.op = .Replace_Reserve
		}
		_, accepted := rebuild(a, b, p.plan, p.h, p.h.identity, p.cur.revision, read_next, &p.journal)
		testing.expectf(t, !accepted, "tampered field %d", field)
	}
}

@(test)
test_prompt_retry_stays_out_of_other_modes :: proc(t: ^testing.T) {
	plan, code := fc.plan_compile(transmute([]u8)string(PR_AGENT), context.allocator)
	if !testing.expect(t, code == .None) {return}
	defer fc.plan_release(&plan)
	review := Review_Header{base = pr_header(), steps = {0, 1, 2, 3}, contract = {0 = 1},
		max_visits = rp.MAX_VISITS, max_equal = rp.MAX_EQUAL, inode = 1}
	testing.expect(t, !review_header_valid(review))
	review.base.prompt_retry = false
	testing.expect(t, review_header_valid(review))

	h := pr_header()
	seed := Seed{kind = .Ready, manifest = {0 = 1}, grant = {0 = 2}}
	commitment, ok := seed_commitment(h.identity, seed)
	testing.expect(t, ok)
	h.identity.policy = derived_policy(seed.manifest, seed.grant, commitment)
	testing.expect(t, !seed_valid(plan, h, seed))
	h.prompt_retry = false
	testing.expect(t, seed_valid(plan, h, seed))
}
