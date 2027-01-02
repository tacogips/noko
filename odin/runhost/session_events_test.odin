#+test
package runhost

import rs "../runstate"
import "core:testing"

@(private = "file")
rec :: proc(revision: u64, op: rs.Operation, serial: u32 = 0, attempt: u64 = 0) -> rs.Record {
	r := rs.Record{revision = revision, expected = revision - 1}
	r.event.op = op
	r.event.key.ticket.serial = serial
	r.event.key.attempt = attempt
	return r
}

// Feed a journal with head h: operation kinds cycle and every record carries
// a distinct serial and attempt so row mixing is visible.
@(private = "file")
feed :: proc(acc: ^Page_Acc, head: u64) {
	acc_observe(acc, 1, nil)
	for rev in u64(2) ..= head {
		op := rs.Operation(u8(rev) % 4)
		r := rec(rev, op, u32(rev), rev + 100)
		acc_observe(acc, rev, &r)
	}
}

@(private = "file")
page_of :: proc(head, after, limit: u64) -> (Event_Page, bool) {
	acc: Page_Acc
	acc_init(&acc, after, limit)
	feed(&acc, head)
	page, reason := acc_finish(&acc, 7, head, true)
	return page, reason == .None
}

@(test)
pages_follow_the_exclusive_slice :: proc(t: ^testing.T) {
	// H = 5 and limit 2 gives [2,3], [4,5], [].
	p, ok := page_of(5, 0, 2)
	testing.expect(t, ok)
	testing.expect_value(t, p.count, 2)
	testing.expect_value(t, p.rows[0].revision, 2)
	testing.expect_value(t, p.rows[1].revision, 3)
	testing.expect_value(t, p.next_after, 3)
	testing.expect(t, p.has_more)
	p, ok = page_of(5, p.next_after, 2)
	testing.expect(t, ok)
	testing.expect_value(t, p.count, 2)
	testing.expect_value(t, p.rows[0].revision, 4)
	testing.expect_value(t, p.next_after, 5)
	testing.expect(t, !p.has_more)
	p, ok = page_of(5, 5, 2)
	testing.expect(t, ok)
	testing.expect_value(t, p.count, 0)
	testing.expect_value(t, p.next_after, 5)
	testing.expect(t, !p.has_more)
}

@(test)
after_one_and_zero_are_the_same_page :: proc(t: ^testing.T) {
	a, aok := page_of(6, 0, 3)
	b, bok := page_of(6, 1, 3)
	testing.expect(t, aok && bok)
	testing.expect_value(t, a.count, 3)
	testing.expect_value(t, b.count, 3)
	testing.expect_value(t, a.rows[0].revision, 2)
	testing.expect_value(t, b.rows[0].revision, 2)
	// The cursor echoes the input only for an empty page.
	h, hok := page_of(1, 0, 4)
	testing.expect(t, hok)
	testing.expect_value(t, h.count, 0)
	testing.expect_value(t, h.next_after, 0)
	testing.expect(t, !h.has_more)
}

@(test)
beyond_head_and_invalid_arguments_are_rejected :: proc(t: ^testing.T) {
	_, ok := page_of(5, 6, 2)
	testing.expect(t, !ok)
	testing.expect(t, !events_args_ok(0, 0, 1))
	testing.expect(t, !events_args_ok(1, rs.MAX_REVISION + 1, 1))
	testing.expect(t, !events_args_ok(1, 0, 0))
	testing.expect(t, !events_args_ok(1, 0, SESSION_EVENTS_MAX_LIMIT + 1))
	testing.expect(t, events_args_ok(max(u64), rs.MAX_REVISION, SESSION_EVENTS_MAX_LIMIT))
}

@(test)
every_row_keeps_its_own_attempt :: proc(t: ^testing.T) {
	// A reissued ticket with a new attempt stays two rows.
	acc: Page_Acc
	acc_init(&acc, 0, 8)
	acc_observe(&acc, 1, nil)
	a := rec(2, .Dispatch, 3, 1)
	b := rec(3, .Dispatch, 3, 2)
	c := rec(4, .Stop)
	acc_observe(&acc, 2, &a)
	acc_observe(&acc, 3, &b)
	acc_observe(&acc, 4, &c)
	p, reason := acc_finish(&acc, 9, 4, true)
	testing.expect(t, reason == .None)
	testing.expect_value(t, p.count, 3)
	testing.expect(t, p.rows[0].has_key && p.rows[1].has_key && !p.rows[2].has_key)
	testing.expect_value(t, p.rows[0].attempt, 1)
	testing.expect_value(t, p.rows[1].attempt, 2)
	testing.expect_value(t, p.rows[2].serial, 0)
}

@(test)
failed_confirmation_publishes_nothing :: proc(t: ^testing.T) {
	acc: Page_Acc
	acc_init(&acc, 0, 4)
	feed(&acc, 5)
	p, reason := acc_finish(&acc, 7, 5, false)
	testing.expect(t, reason != .None)
	testing.expect_value(t, p, Event_Page{})
}

@(test)
gaps_duplicates_and_head_skew_latch_failure :: proc(t: ^testing.T) {
	r2 := rec(2, .Reserve)
	r4 := rec(4, .Reserve)
	acc: Page_Acc
	acc_init(&acc, 0, 4)
	acc_observe(&acc, 1, nil)
	acc_observe(&acc, 2, &r2)
	acc_observe(&acc, 4, &r4)
	_, reason := acc_finish(&acc, 7, 4, true)
	testing.expect(t, reason != .None)
	// A duplicate revision.
	acc_init(&acc, 0, 4)
	acc_observe(&acc, 1, nil)
	acc_observe(&acc, 2, &r2)
	acc_observe(&acc, 2, &r2)
	_, reason = acc_finish(&acc, 7, 2, true)
	testing.expect(t, reason != .None)
	// A record whose own revision disagrees with the observation.
	acc_init(&acc, 0, 4)
	acc_observe(&acc, 1, nil)
	acc_observe(&acc, 2, &r4)
	_, reason = acc_finish(&acc, 7, 2, true)
	testing.expect(t, reason != .None)
	// Coverage ends before the confirmed head.
	acc_init(&acc, 0, 4)
	acc_observe(&acc, 1, nil)
	acc_observe(&acc, 2, &r2)
	_, reason = acc_finish(&acc, 7, 3, true)
	testing.expect(t, reason != .None)
	// A record before the header is never accepted.
	acc_init(&acc, 0, 4)
	acc_observe(&acc, 2, &r2)
	_, reason = acc_finish(&acc, 7, 2, true)
	testing.expect(t, reason != .None)
}

@(test)
overflow_past_inline_capacity_latches_failure :: proc(t: ^testing.T) {
	acc: Page_Acc
	acc_init(&acc, 0, SESSION_EVENTS_MAX_LIMIT + 1)
	acc_observe(&acc, 1, nil)
	for rev in u64(2) ..= SESSION_EVENTS_MAX_LIMIT + 3 {
		r := rec(rev, .Dispatch, 1, 1)
		acc_observe(&acc, rev, &r)
	}
	testing.expect(t, acc.failed)
	testing.expect(t, acc.count == SESSION_EVENTS_MAX_LIMIT)
	page, reason := acc_finish(&acc, 7, SESSION_EVENTS_MAX_LIMIT + 3, true)
	testing.expect(t, reason == .Bad_Result)
	testing.expect(t, page == Event_Page{})
}

@(test)
canonical_u64_boundaries :: proc(t: ^testing.T) {
	cases := [?]struct {
		s:  string,
		v:  u64,
		ok: bool,
	}{
		{"0", 0, true}, {"1", 1, true}, {"4096", 4096, true}, {"18446744073709551615", max(u64), true},
		{"18446744073709551616", 0, false}, {"99999999999999999999", 0, false}, {"", 0, false}, {"00", 0, false},
		{"01", 0, false}, {"+1", 0, false}, {"-1", 0, false}, {"1 ", 0, false}, {"1\x00", 0, false},
	}
	for c in cases {
		v, ok := canonical_u64(c.s)
		testing.expectf(t, ok == c.ok && v == c.v, "%q", c.s)
	}
}

@(test)
format_is_redacted_fixed_order_json :: proc(t: ^testing.T) {
	acc: Page_Acc
	acc_init(&acc, 0, 8)
	acc_observe(&acc, 1, nil)
	d := rec(2, .Dispatch, 1, 1)
	c := rec(3, .Complete, 1, 1)
	c.event.outcome = .Success
	c.terminal.cause = .Succeeded
	acc_observe(&acc, 2, &d)
	acc_observe(&acc, 3, &c)
	page, reason := acc_finish(&acc, 7, 3, true)
	testing.expect(t, reason == .None)
	storage: [1 << 12]u8
	b := Builder{buf = storage[:], ok = true}
	format_event_page(&b, &page)
	testing.expect(t, b.ok)
	want := `{"sessionId":"7","headRevision":"3","nextAfter":"3","hasMore":false,"events":[` +
		`{"revision":"2","kind":"dispatch","serial":"1","attempt":"1","outcome":null,"cause":null},` +
		`{"revision":"3","kind":"complete","serial":"1","attempt":"1","outcome":"success","cause":"succeeded"}]}` + "\n"
	testing.expect_value(t, string(storage[:b.n]), want)
}

// docs/migration/noko-session-events.md and noko-reconcile-reads.md name the
// kinds that carry a ticket. The prompt kinds have no written rule yet.
@(test)
only_ticket_kinds_carry_serial_and_attempt :: proc(t: ^testing.T) {
	keyed := [?]rs.Operation{.Dispatch, .Progress, .Complete, .Park, .Answer_True, .Answer_False, .Reconcile, .Loss}
	bare := [?]rs.Operation{.Reserve, .Stop, .Poll, .Recover, .Replace_Reserve}
	for op in keyed {
		r := rec(9, op, 3, 4)
		row := event_row_of(9, &r)
		testing.expectf(t, row.has_key && row.serial == 3 && row.attempt == 4, "%v carries its ticket", op)
	}
	for op in bare {
		r := rec(9, op, 3, 4)
		row := event_row_of(9, &r)
		testing.expectf(t, !row.has_key && row.serial == 0 && row.attempt == 0, "%v carries no ticket", op)
	}
}
