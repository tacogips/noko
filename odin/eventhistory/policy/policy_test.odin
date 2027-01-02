#+test
package eventpolicy

import "core:testing"

@(test)
test_limit_domain :: proc(t: ^testing.T) {
	testing.expect(t, !limit_ok(0))
	testing.expect(t, limit_ok(1))
	testing.expect(t, limit_ok(1000))
	testing.expect(t, !limit_ok(1001))
	expected := [4]int{1, 7, 1000, 1}
	for text, i in ([]string{"1", "+7", "1000", "0001"}) {
		value, ok := parse_limit(text)
		testing.expect(t, ok)
		testing.expect_value(t, value, expected[i])
	}
	for text in ([]string{"", "+", "-1", "0", "1001", "1.0", " 1", "4294967297", "99999999999999999999"}) {
		_, ok := parse_limit(text)
		testing.expectf(t, !ok, "accepted %q", text)
	}
}

@(test)
test_window_keeps_newest :: proc(t: ^testing.T) {
	for limit in 1 ..= 5 {
		w, ok := window_init(limit)
		testing.expect(t, ok)
		ring: [5]int
		for record in 1 ..= 12 {
			ring[window_push(&w)] = record
			testing.expect_value(t, w.count, min(record, limit))
			for i in 0 ..< w.count {
				testing.expect_value(t, ring[window_newest(w, i)], record - i)
			}
		}
	}
	_, ok := window_init(0)
	testing.expect(t, !ok)
}

@(test)
test_order_outcome_status :: proc(t: ^testing.T) {
	testing.expect(t, precedes(Key{2, 1}, Key{1, 9}))
	testing.expect(t, precedes(Key{1, 2}, Key{1, 1}))
	testing.expect(t, !precedes(Key{1, 1}, Key{1, 1}))
	testing.expect(t, precedes(Key{max(i64), min(i64)}, Key{min(i64), max(i64)}))
	testing.expect_value(t, summary_state("pending"), "claimed")
	testing.expect_value(t, summary_state("delivered"), "delivered")
	testing.expect_value(t, summary_state("rejected"), "rejected")
	testing.expect_value(t, summary_state("no_effect"), "rejected")
	testing.expect_value(t, summary_state("uncertain"), "dispatch_started")
	testing.expect_value(t, summary_state("Delivered"), "dispatch_started")
	for kind in Kind {
		testing.expect(t, matches(.Any, kind))
		testing.expect_value(t, matches(.Failed, kind), kind == .Failed)
	}
	_, upper := status_of("Failed")
	testing.expect(t, !upper)
	testing.expect(t, publishable(true, true, false))
	testing.expect(t, !publishable(false, true, false))
	testing.expect(t, !publishable(true, false, false))
	testing.expect(t, !publishable(true, true, true))
}

@(test)
test_exact_decisions :: proc(t: ^testing.T) {
	key := Receipt_Key{"source", "event", "rule"}
	testing.expect_value(t, exact_select("", "", key, "event", {}, false), Exact_Decision.Invalid)
	testing.expect_value(t, exact_select("id", "ID", key, "other", {}, false), Exact_Decision.Ignore)
	testing.expect_value(t, exact_select("id", "id", key, "event", {}, false), Exact_Decision.Retain)
	testing.expect_value(t, exact_select("id", "id", key, "event", key, true), Exact_Decision.Retain)
	testing.expect_value(t, exact_select("id", "id", key, "other", key, true), Exact_Decision.Conflict)
	for different in ([]Receipt_Key{{"other", "event", "rule"}, {"source", "other", "rule"}, {"source", "event", "other"}}) {
		testing.expect_value(t, exact_select("id", "id", different, different.event, key, true), Exact_Decision.Conflict)
	}
	testing.expect_value(t, exact_finish(false, false), Exact_Finish.Refuse)
	testing.expect_value(t, exact_finish(false, true), Exact_Finish.Refuse)
	testing.expect_value(t, exact_finish(true, false), Exact_Finish.Miss)
	testing.expect_value(t, exact_finish(true, true), Exact_Finish.Release)
}
