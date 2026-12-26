#+test
package runstate

import "core:testing"
import fc "../flowcore"

RP_JSON :: `{"format":"noko-local-v1","id":"replace","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"ok"}],
"steps":[{"id":"start","nodeId":"seed"}],"transitions":[]}`

@(private = "file")
rp_header :: proc(monitored: bool) -> Header {
	return Header{
		identity = {run_id = 21, definition = {0 = 5}, policy = {0 = 6}},
		limit = 1, deadline_ms = 100000, stall_ms = 10, monitored = monitored,
	}
}

@(private = "file")
Rp :: struct {
	plan: ^fc.Plan,
	h: Header,
	cur, scr: ^Workspace,
}

@(private = "file")
rp_open :: proc(monitored: bool) -> (rp: Rp, ok: bool) {
	p, code := fc.plan_compile(transmute([]u8)string(RP_JSON), context.allocator)
	if code != .None || p == nil {return {}, false}
	rp = {plan = p, h = rp_header(monitored), cur = new(Workspace), scr = new(Workspace)}
	if !create(rp.cur, p, rp.h) {rp_close(&rp); return {}, false}
	return rp, true
}

@(private = "file")
rp_close :: proc(rp: ^Rp) {
	free(rp.cur)
	free(rp.scr)
	fc.plan_release(&rp.plan)
}

// Prepare one command and take the scratch as the head only when it applies.
@(private = "file")
rp_step :: proc(rp: ^Rp, now: u64, event: Event, cancel := false) -> Decision {
	d := prepare(rp.cur, rp.plan, rp.h.identity, rp.cur.revision, {now_ms = now, cancel = cancel}, {event = event}, rp.scr)
	if d.status == .Prepared {rp.cur, rp.scr = rp.scr, rp.cur}
	return d
}

// Reserve at 1 and dispatch at 2, returning the first key.
@(private = "file")
rp_dispatched :: proc(t: ^testing.T, rp: ^Rp) -> (key: Key, ok: bool) {
	r := rp_step(rp, 1, {op = .Reserve})
	if r.status != .Prepared {testing.expect_value(t, r.status, Status.Prepared); return {}, false}
	key = r.record.issued[0]
	d := rp_step(rp, 2, {op = .Dispatch, key = key})
	testing.expect_value(t, d.status, Status.Prepared)
	return key, d.status == .Prepared
}

@(test)
test_replace_reserve_rejected_in_legacy_mode :: proc(t: ^testing.T) {
	rp, ok := rp_open(false)
	testing.expect(t, ok)
	if !ok {return}
	defer rp_close(&rp)
	key, live := rp_dispatched(t, &rp)
	if !live {return}
	saved := new(Workspace)
	defer free(saved)
	saved^ = rp.cur^
	d := rp_step(&rp, 3, {op = .Replace_Reserve, key = key})
	testing.expect_value(t, d.status, Status.Invalid)
	testing.expect(t, d.record == Record{} && rp.cur^ == saved^)
	// The legacy stall freeze is unchanged.
	stall := rp_step(&rp, 500, {op = .Poll})
	testing.expect_value(t, stall.status, Status.Prepared)
	testing.expect_value(t, rp.cur.terminal.cause, Cause.Stalled)
}

@(test)
test_monitored_header_defers_stall_and_replaces :: proc(t: ^testing.T) {
	rp, ok := rp_open(true)
	testing.expect(t, ok)
	if !ok {return}
	defer rp_close(&rp)
	old, live := rp_dispatched(t, &rp)
	if !live {return}
	// A stalled dispatch is not frozen by runstate when monitored.
	idle := rp_step(&rp, 500, {op = .Poll})
	testing.expect_value(t, idle.status, Status.Idle)
	testing.expect_value(t, rp.cur.terminal.cause, Cause.None)

	r := rp_step(&rp, 501, {op = .Replace_Reserve, key = old})
	testing.expect_value(t, r.status, Status.Prepared)
	fresh := r.record.issued[0]
	testing.expect(t, r.record.issued_count == 1 && fresh.ticket == old.ticket && fresh.attempt == old.attempt + 1)
	testing.expect(t, rp.cur.active_n == 1 && rp.cur.active[0].key == fresh && rp.cur.active[0].phase == .Reserved)
	testing.expect(t, rp.cur.active[0].dispatch_revision == 0 && rp.cur.active[0].last_progress_ms == 0)
	// The logical ticket keeps its single scheduler claim.
	testing.expect_value(t, rp.cur.scheduler.used, u32(1))
	testing.expect_value(t, rp.cur.highest_attempt, u64(2))

	// The old attempt is fenced and a duplicate replacement is stale.
	late := rp_step(&rp, 502, {op = .Complete, key = old, outcome = .Success})
	testing.expect_value(t, late.status, Status.Stale)
	again := rp_step(&rp, 502, {op = .Replace_Reserve, key = old})
	testing.expect_value(t, again.status, Status.Stale)
	// A reserved successor cannot itself be replaced before it is dispatched.
	early := rp_step(&rp, 502, {op = .Replace_Reserve, key = fresh})
	testing.expect_value(t, early.status, Status.Stale)

	d := rp_step(&rp, 503, {op = .Dispatch, key = fresh})
	testing.expect_value(t, d.status, Status.Prepared)
	done := rp_step(&rp, 504, {op = .Complete, key = fresh, outcome = .Success})
	testing.expect_value(t, done.status, Status.Prepared)
	testing.expect_value(t, rp.cur.terminal.cause, Cause.Succeeded)
	// Nothing is replaced after an accepted result.
	after := rp_step(&rp, 505, {op = .Replace_Reserve, key = fresh})
	testing.expect_value(t, after.status, Status.Frozen)
}

@(test)
test_replace_reserve_cancel_and_deadline_win :: proc(t: ^testing.T) {
	for cancel in ([2]bool{true, false}) {
		rp, ok := rp_open(true)
		testing.expect(t, ok)
		if !ok {return}
		defer rp_close(&rp)
		key, live := rp_dispatched(t, &rp)
		if !live {return}
		now := u64(50) if cancel else rp.h.deadline_ms
		d := rp_step(&rp, now, {op = .Replace_Reserve, key = key}, cancel)
		testing.expect_value(t, d.status, Status.Prepared)
		testing.expect(t, d.record.event.op != .Replace_Reserve && d.record.issued_count == 0)
		want := Cause.Cancelled if cancel else Cause.Timeout
		testing.expect_value(t, rp.cur.terminal.cause, want)
	}
}

@(test)
test_replace_reserve_requires_dispatched_and_plain_event :: proc(t: ^testing.T) {
	rp, ok := rp_open(true)
	testing.expect(t, ok)
	if !ok {return}
	defer rp_close(&rp)
	r := rp_step(&rp, 1, {op = .Reserve})
	key := r.record.issued[0]
	// A merely reserved attempt has no dispatch to replace.
	d := rp_step(&rp, 2, {op = .Replace_Reserve, key = key})
	testing.expect_value(t, d.status, Status.Stale)
	// The event carries no outcome or stop reason.
	bad := rp_step(&rp, 2, {op = .Replace_Reserve, key = key, outcome = .Failed})
	testing.expect_value(t, bad.status, Status.Invalid)
	bad = rp_step(&rp, 2, {op = .Replace_Reserve, key = key, reason = .Cancel})
	testing.expect_value(t, bad.status, Status.Invalid)
	zero := rp_step(&rp, 2, {op = .Replace_Reserve})
	testing.expect_value(t, zero.status, Status.Stale)
}

@(test)
test_replace_reserve_attempt_cap :: proc(t: ^testing.T) {
	rp, ok := rp_open(true)
	testing.expect(t, ok)
	if !ok {return}
	defer rp_close(&rp)
	key, live := rp_dispatched(t, &rp)
	if !live {return}
	now := u64(3)
	for i in 0 ..< MAX_REPLACEMENTS {
		d := rp_step(&rp, now, {op = .Replace_Reserve, key = key})
		testing.expectf(t, d.status == .Prepared, "replacement %d", i)
		if d.status != .Prepared {return}
		key = d.record.issued[0]
		testing.expect_value(t, key.attempt, u64(i) + 2)
		now += 1
		dd := rp_step(&rp, now, {op = .Dispatch, key = key})
		testing.expect_value(t, dd.status, Status.Prepared)
		now += 1
	}
	// One more would pass limit plus the replacement bound. Nothing changes.
	saved := new(Workspace)
	defer free(saved)
	saved^ = rp.cur^
	over := rp_step(&rp, now, {op = .Replace_Reserve, key = key})
	testing.expect_value(t, over.status, Status.Idle)
	testing.expect(t, over.record == Record{} && rp.cur^ == saved^)
	testing.expect(t, rp.cur.highest_attempt == u64(rp.h.limit) + MAX_REPLACEMENTS)
}

@(test)
test_replace_reserve_journal_replay :: proc(t: ^testing.T) {
	rp, ok := rp_open(true)
	testing.expect(t, ok)
	if !ok {return}
	defer rp_close(&rp)
	j: Journal
	r := rp_step(&rp, 1, {op = .Reserve})
	old := r.record.issued[0]
	d := rp_step(&rp, 2, {op = .Dispatch, key = old})
	rep := rp_step(&rp, 600, {op = .Replace_Reserve, key = old})
	testing.expect(t, r.status == .Prepared && d.status == .Prepared && rep.status == .Prepared)
	j.n = 3
	j.records[0], j.records[1], j.records[2] = r.record, d.record, rep.record
	a, b := new(Workspace), new(Workspace)
	defer free(a)
	defer free(b)
	head, rebuilt := rebuild(a, b, rp.plan, rp.h, rp.h.identity, 4, read_next, &j)
	testing.expect(t, rebuilt && head != nil && head^ == rp.cur^)

	// A legacy header refuses the record on replay.
	j.cursor = 0
	legacy := rp.h
	legacy.monitored = false
	_, accepted := rebuild(a, b, rp.plan, legacy, legacy.identity, 4, read_next, &j)
	testing.expect(t, !accepted)

	// A changed fresh attempt, old key or an impossible time is not the
	// canonical record. Pure replay stores no digest, so a time that is merely
	// later but still legal is an input, not corruption; that byte-level case
	// is covered against the sealed record in the runstore monitor tests.
	for field in 0 ..< 4 {
		j.cursor = 0
		j.records[2] = rep.record
		switch field {
		case 0: j.records[2].issued[0].attempt += 1
		case 1: j.records[2].event.key.attempt += 1
		case 2: j.records[2].now_ms = 1 // earlier than the prior record at 2
		case 3: j.records[2].now_ms = rp.h.deadline_ms + 1 // past the deadline, not a terminal
		}
		_, accepted = rebuild(a, b, rp.plan, rp.h, rp.h.identity, 4, read_next, &j)
		testing.expectf(t, !accepted, "tampered field %d", field)
	}
}

@(test)
test_monitored_header_needs_a_stall_window :: proc(t: ^testing.T) {
	h := rp_header(true)
	testing.expect(t, header_valid(h))
	h.stall_ms = 0
	testing.expect(t, !header_valid(h))
	h.monitored = false
	testing.expect(t, header_valid(h))
}
