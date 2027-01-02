#+test
package sessionreport

import "core:testing"

@(test)
session_status_table_is_exhaustive :: proc(t: ^testing.T) {
	want := [Cause]Session_Status{
		.None = .Running, .Succeeded = .Completed, .Cancelled = .Cancelled, .Failed = .Failed,
		.Step_Limit = .Failed, .Timeout = .Failed, .Stalled = .Failed, .Ambiguous = .Failed,
		.Exhausted = .Failed, .Internal = .Failed, .Out_Of_Memory = .Failed,
	}
	for c in Cause {
		testing.expect_value(t, session_status(c, false, false), want[c])
	}
	testing.expect_value(t, session_status(.None, true, false), Session_Status.Created)
	testing.expect_value(t, session_status(.None, true, true), Session_Status.Created)
	testing.expect_value(t, session_status(.None, false, true), Session_Status.Suspended)
	testing.expect_value(t, session_status(.Failed, true, true), Session_Status.Failed)
}

@(test)
execution_status_table_refuses_unlisted_rows :: proc(t: ^testing.T) {
	for d in Disposition {
		for o in Outcome {
			for c in Cause {
				status, ok := execution_status(d, o, c)
				terminal := c != .None
				want_ok: bool
				want: Execution_Status
				switch d {
				case .Completed:
					want_ok = o != .None && (o != .Lost || terminal)
					if o == .Success {want = .Completed}
					else if o == .Cancelled {want = .Cancelled}
					else if o == .Lost {want = .Running}
					else {want = .Failed}
				case .Replaced:
					want_ok, want = o == .None, .Failed
				case .Open:
					want_ok, want = o == .None && !terminal, .Running
				case .Closed_Uncertain:
					want_ok, want = o == .None && terminal, .Running
				}
				testing.expect_value(t, ok, want_ok)
				if ok {testing.expect_value(t, status, want)}
			}
		}
	}
}

@(test)
stale_boundaries_follow_independent_vectors :: proc(t: ^testing.T) {
	// The last safe product and its successor, written out independently.
	SAFE :: u64(9223372036854775)
	TOP :: u64(9223372036854775807)
	testing.expect_value(t, limit_ms(0), u64(0))
	testing.expect_value(t, limit_ms(SAFE), u64(9223372036854775000))
	testing.expect_value(t, limit_ms(SAFE + 1), TOP)
	testing.expect_value(t, limit_ms(TOP), TOP)
	testing.expect_value(t, limit_ms(18446744073709552), TOP)
	testing.expect(t, !stale(true, 0, true, 0))
	testing.expect(t, stale(true, 0, true, 1))
	testing.expect(t, !stale(true, 2, true, 1999))
	testing.expect(t, !stale(true, 2, true, 2000))
	testing.expect(t, stale(true, 2, true, 2001))
	testing.expect(t, !stale(true, TOP, true, TOP))
	testing.expect(t, stale(true, TOP, true, max(u64)))
	testing.expect(t, stale(true, TOP, false, 0))
	testing.expect(t, !stale(false, 0, false, 0))
	testing.expect(t, !stale(false, 0, true, max(u64)))
}

@(test)
age_truncates_and_clamps :: proc(t: ^testing.T) {
	testing.expect_value(t, age_from_ns(2_000_000, 0), u64(2))
	testing.expect_value(t, age_from_ns(2_000_000, 1), u64(1))
	testing.expect_value(t, age_from_ns(5, 6), u64(0))
	testing.expect_value(t, age_from_ns(max(i64), min(i64)), max(u64) / 1_000_000)
}

@(test)
insertion_orders_ids_and_refuses_duplicates :: proc(t: ^testing.T) {
	ids: [3]u64
	n := 0
	testing.expect(t, sorted_insert(ids[:], &n, 10))
	testing.expect(t, sorted_insert(ids[:], &n, 2))
	testing.expect(t, !sorted_insert(ids[:], &n, 10))
	testing.expect(t, sorted_insert(ids[:], &n, 7))
	testing.expect(t, !sorted_insert(ids[:], &n, 1))
	testing.expect_value(t, n, 3)
	testing.expect_value(t, ids, [3]u64{2, 7, 10})
}

@(test)
publication_needs_every_stage_once :: proc(t: ^testing.T) {
	testing.expect(t, publication(true, true, true, true, true, 0))
	for bit in 0 ..< 5 {
		f := [5]bool{true, true, true, true, true}
		f[bit] = false
		testing.expect(t, !publication(f[0], f[1], f[2], f[3], f[4], 0))
	}
	testing.expect(t, !publication(true, true, true, true, true, 1))
}

@(test)
recent_events_keep_the_last_twenty_in_order :: proc(t: ^testing.T) {
	// Batches of seven fold to the same suffix as one trim of the whole list.
	whole, folded, batch: Recent
	all: [63]Event_Class
	for i in 0 ..< len(all) {
		all[i] = Event_Class(1 + (i * 3 + i / 5) % 5)
		recent_push(&whole, all[i])
		recent_push(&batch, all[i])
		if batch.n == 7 {
			recent_fold(&folded, batch)
			batch = {}
		}
	}
	testing.expect_value(t, batch.n, 0)
	testing.expect_value(t, folded, whole)
	testing.expect_value(t, folded.n, RECENT_EVENT_LIMIT)
	for c, i in folded.items {testing.expect_value(t, c, all[len(all) - RECENT_EVENT_LIMIT + i])}

	recent_push(&folded, .None)
	testing.expect_value(t, folded, whole)
	recent_keep(&folded, 2)
	testing.expect(t, folded.n == 2 && folded.items[0] == all[61] && folded.items[1] == all[62] && folded.items[2] == .None)
	recent_keep(&folded, 0)
	testing.expect_value(t, folded, Recent{})

	names := [Event_Class]string{.None = "", .Output = "output", .Snapshot = "snapshot", .Warning = "warning", .Usage = "usage", .Other = "other"}
	for c in Event_Class {testing.expect_value(t, event_class_name(c), names[c])}
}

@(test)
event_batches_join_only_their_own_sequence :: proc(t: ^testing.T) {
	testing.expect(t, batch_follows(0, 1, 1))
	testing.expect(t, batch_follows(4, 7, 3))
	// A repeated, overlapping or gapped batch is refused.
	testing.expect(t, !batch_follows(4, 4, 1))
	testing.expect(t, !batch_follows(4, 6, 3))
	testing.expect(t, !batch_follows(4, 8, 3))
	// Only a full suffix may skip a prefix.
	testing.expect(t, batch_follows(4, 30, RECENT_EVENT_LIMIT))
	testing.expect(t, !batch_follows(4, 30, RECENT_EVENT_LIMIT - 1))
	testing.expect(t, !batch_follows(0, 0, 0))
	testing.expect(t, !batch_follows(0, 2, 3))
	testing.expect(t, !batch_follows(0, 40, RECENT_EVENT_LIMIT + 1))

	testing.expect(t, batch_owned(true, true, 1))
	testing.expect(t, !batch_owned(false, true, 1))
	testing.expect(t, !batch_owned(true, false, 1))
	testing.expect(t, !batch_owned(true, true, 0))
}
