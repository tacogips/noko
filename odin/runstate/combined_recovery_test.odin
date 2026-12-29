#+test
package runstate

import "core:testing"
import fc "../flowcore"

// One Dispatch prefix driven under every recovery mode through the public
// prepare, apply and rebuild operations.

@(private = "file")
CR_AGENT :: `{"format":"noko-local-v1","id":"joined","entryStepId":"start",
"nodes":[{"id":"seed","kind":"literal","text":"go"},{"id":"ag","kind":"agent"}],
"steps":[{"id":"start","nodeId":"seed"},{"id":"work","nodeId":"ag"}],
"transitions":[{"fromStepId":"start","target":{"kind":"local","toStepId":"work"}}]}`

@(private = "file")
Cr_Mode :: enum {Legacy, Paused, Monitored, Prompt}

@(private = "file")
Cr :: struct {
	t: ^testing.T,
	mode: Cr_Mode,
	plan: ^fc.Plan,
	h: Header,
	cur, scr: ^Workspace,
	journal: Journal,
	// The dispatched agent attempt.
	key: Key,
}

@(private = "file")
cr_close :: proc(c: ^Cr) {
	free(c.cur)
	free(c.scr)
	fc.plan_release(&c.plan)
	free(c)
}

@(private = "file")
cr_keep :: proc(c: ^Cr, record: Record) {
	c.journal.records[c.journal.n] = record
	c.journal.n += 1
	c.cur, c.scr = c.scr, c.cur
}

@(private = "file")
cr_step :: proc(c: ^Cr, now: u64, event: Event) -> (Record, bool) {
	d := prepare(c.cur, c.plan, c.h.identity, c.cur.revision, {now_ms = now}, {event = event}, c.scr)
	if !testing.expectf(c.t, d.status == .Prepared, "%v %v: %v", c.mode, event.op, d.status) {return {}, false}
	cr_keep(c, d.record)
	return d.record, true
}

// Reserve and dispatch the literal seed, settle it, then reserve and dispatch
// the agent. Every mode commits exactly these five records.
@(private = "file")
cr_open :: proc(t: ^testing.T, mode: Cr_Mode) -> (c: ^Cr, ok: bool) {
	plan, code := fc.plan_compile(transmute([]u8)string(CR_AGENT), context.allocator)
	if !testing.expect(t, code == .None && plan != nil) {return nil, false}
	c = new(Cr)
	c^ = {t = t, mode = mode, plan = plan, cur = new(Workspace), scr = new(Workspace)}
	c.h = Header{
		identity = {run_id = 91, definition = {0 = 5}, policy = {0 = 6}},
		limit = 4, deadline_ms = 100000, stall_ms = 1000,
		monitored = mode == .Monitored || mode == .Prompt, prompt_retry = mode == .Prompt,
	}
	created := create_v2(c.cur, plan, c.h) if mode == .Paused else create(c.cur, plan, c.h)
	if !testing.expect(t, created) {cr_close(c); return nil, false}
	for round in 0..<2 {
		r, reserved := cr_step(c, 2, {op = .Reserve})
		if !reserved {cr_close(c); return nil, false}
		c.key = r.issued[0]
		_, dispatched := cr_step(c, 2, {op = .Dispatch, key = c.key})
		if !dispatched {cr_close(c); return nil, false}
		if round == 0 {
			_, settled := cr_step(c, 2, {op = .Complete, key = c.key, outcome = .Success})
			if !settled {cr_close(c); return nil, false}
		}
	}
	return c, true
}

@(private = "file")
cr_replays :: proc(c: ^Cr, revision: u64, v2: bool) -> bool {
	a, b := new(Workspace), new(Workspace)
	defer free(a)
	defer free(b)
	c.journal.cursor = 0
	head: ^Workspace
	ok: bool
	if v2 {
		head, ok = rebuild_v2(a, b, c.plan, c.h, c.h.identity, revision, read_next, &c.journal)
	} else {
		head, ok = rebuild(a, b, c.plan, c.h, c.h.identity, revision, read_next, &c.journal)
	}
	return ok && head != nil && head^ == c.cur^
}

// What each mode says about a tag sent to its dispatched head. Prepared marks
// an admitted tag, which the refusal sweep leaves to the positive tests.
@(private = "file")
cr_expected :: proc(mode: Cr_Mode, op: Operation) -> Status {
	#partial switch op {
	case .Replace_Reserve: return .Prepared if mode == .Monitored else .Invalid
	case .Reconcile, .Loss: return .Prepared if mode == .Paused else .Invalid
	case .Prompt_Reject: return .Prepared if mode == .Prompt else .Invalid
	case .Prompt_Retry: return .Stale if mode == .Prompt else .Invalid
	case .Watch_Meta: return .Invalid
	}
	return .Invalid
}

@(test)
test_combined_tags_are_refused_outside_their_mode :: proc(t: ^testing.T) {
	ops := [?]Operation{.Replace_Reserve, .Reconcile, .Loss, .Prompt_Reject, .Prompt_Retry, Operation(15), Operation(255)}
	for mode in Cr_Mode {
		c, ok := cr_open(t, mode)
		if !ok {return}
		defer cr_close(c)
		saved := new(Workspace)
		defer free(saved)
		saved^ = c.cur^
		revision := c.cur.revision
		v2 := mode == .Paused

		// A valid record at this head, used to carry each foreign tag.
		control := prepare(c.cur, c.plan, c.h.identity, revision, {now_ms = 3, cancel = true}, {event = {op = .Poll}}, c.scr)
		if !testing.expect_value(t, control.status, Status.Prepared) {return}

		for op in ops {
			want := cr_expected(mode, op)
			if want == .Prepared {continue}
			event := Event{op = op, key = c.key}
			if op == .Reconcile {event.outcome = .Failed}
			if op == .Loss {event.outcome = .Lost}
			for cancel in ([2]bool{false, true}) {
				d := prepare(c.cur, c.plan, c.h.identity, revision, {now_ms = 3, cancel = cancel}, {event = event}, c.scr)
				testing.expectf(t, d.status == want && d.record == (Record{}), "%v %v: %v", mode, op, d.status)
				testing.expectf(t, c.cur^ == saved^, "%v %v changed the head", mode, op)
			}
			stored := control.record
			stored.event = event
			c.scr.revision = 0xfeed
			testing.expectf(t, !apply_record(c.cur, c.plan, stored, nil, c.scr), "%v %v applied", mode, op)
			testing.expectf(t, c.cur^ == saved^ && c.scr.revision == 0, "%v %v left scratch usable", mode, op)
			c.journal.records[c.journal.n] = stored
			c.journal.n += 1
			testing.expectf(t, !cr_replays(c, stored.revision, v2), "%v %v replayed", mode, op)
			c.journal.n -= 1
		}

		// The same carrier with its own tag applies and replays.
		if !testing.expect(t, apply_record(c.cur, c.plan, control.record, nil, c.scr)) {return}
		cr_keep(c, control.record)
		testing.expect(t, cr_replays(c, c.cur.revision, v2))
	}
}

@(test)
test_combined_parked_and_spent_prompt_recovery_stays_idle :: proc(t: ^testing.T) {
	c, ok := cr_open(t, .Prompt)
	if !ok {return}
	defer cr_close(c)
	old := c.key
	if _, parked := cr_step(c, 3, {op = .Prompt_Reject, key = old}); !parked {return}
	saved := new(Workspace)
	defer free(saved)
	saved^ = c.cur^
	d := prepare(c.cur, c.plan, c.h.identity, c.cur.revision, {now_ms = 4}, {event = {op = .Recover}}, c.scr)
	testing.expect(t, d.status == .Idle && d.record == (Record{}) && c.cur^ == saved^)
	testing.expect(t, cr_replays(c, c.cur.revision, false))

	if _, retried := cr_step(c, 4, {op = .Prompt_Retry, key = old}); !retried {return}
	saved^ = c.cur^
	d = prepare(c.cur, c.plan, c.h.identity, c.cur.revision, {now_ms = 5}, {event = {op = .Recover}}, c.scr)
	testing.expect(t, d.status == .Idle && d.record == (Record{}) && c.cur^ == saved^)
	testing.expect(t, cr_replays(c, c.cur.revision, false))
}

@(test)
test_combined_monitored_replacement_replays :: proc(t: ^testing.T) {
	c, ok := cr_open(t, .Monitored)
	if !ok {return}
	defer cr_close(c)
	old := c.key
	r, replaced := cr_step(c, 3, {op = .Replace_Reserve, key = old})
	if !replaced {return}
	testing.expect(t, r.issued_count == 1 && r.issued[0].ticket == old.ticket && r.issued[0].attempt == old.attempt + 1)
	testing.expect(t, cr_replays(c, c.cur.revision, false))
}

@(test)
test_combined_version_one_takeover_is_ambiguous :: proc(t: ^testing.T) {
	c, ok := cr_open(t, .Legacy)
	if !ok {return}
	defer cr_close(c)
	r, recovered := cr_step(c, 3, {op = .Recover})
	if !recovered {return}
	testing.expect(t, r.terminal.cause == .Ambiguous && r.terminal.uncertain_count == 1 && r.terminal.uncertain[0] == c.key)
	testing.expect(t, cr_replays(c, c.cur.revision, false))
	testing.expect(t, !cr_replays(c, c.cur.revision, true))
}

@(test)
test_combined_version_two_pauses_then_confirms_once :: proc(t: ^testing.T) {
	c, ok := cr_open(t, .Paused)
	if !ok {return}
	defer cr_close(c)
	saved := new(Workspace)
	defer free(saved)
	saved^ = c.cur^
	idle := prepare(c.cur, c.plan, c.h.identity, c.cur.revision, {now_ms = 3}, {event = {op = .Recover}}, c.scr)
	testing.expect(t, idle.status == .Idle && idle.record == (Record{}) && c.cur^ == saved^)
	testing.expect_value(t, project(c.cur), Projection.Paused_Uncertain)

	ev := Evidence{header_digest = DIGEST, id = operation_id(DIGEST, c.key), key = c.key, dispatch_revision = c.cur.active[0].dispatch_revision}
	won, verdict := reconcile_failure(c.cur, c.plan, c.h.identity, c.cur.revision, {now_ms = 4}, ev, c.scr)
	testing.expect_value(t, verdict, Verdict.Accepted)
	if !testing.expect_value(t, won.status, Status.Prepared) {return}
	cr_keep(c, won.record)
	testing.expect_value(t, c.cur.terminal.cause, Cause.Failed)

	saved^ = c.cur^
	again, second := reconcile_failure(c.cur, c.plan, c.h.identity, c.cur.revision, {now_ms = 5}, ev, c.scr)
	testing.expect(t, second == .Frozen && again.record == (Record{}) && c.cur^ == saved^)
	testing.expect(t, cr_replays(c, c.cur.revision, true))
	testing.expect(t, !cr_replays(c, c.cur.revision, false))
}
