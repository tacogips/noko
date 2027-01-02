#+test
package agentquota

import "core:testing"

@(test)
test_decimal_and_window_bounds :: proc(t: ^testing.T) {
	value, ok := decimal_micros("125.000001")
	testing.expect(t, ok && value == 125_000_001)
	bad := [?]string{"", ".1", "1.", "-1", "1e2", "1.0000001", "1000000000.000001", "1000000001"}
	for s in bad {
		_, valid := decimal_micros(s)
		testing.expect(t, !valid)
	}
	value, ok = decimal_micros("1000000000")
	testing.expect(t, ok && value == 1_000_000_000_000_000)
	zero := percent_window(.Five_Hour, 0)
	over := percent_window(.Seven_Day, 125_000_000)
	testing.expect(t, zero.remaining_percent.value == 100_000_000 && !zero.hit)
	testing.expect(t, over.remaining_percent.value == 0 && over.hit && over.used_percent.value == 125_000_000)
}

@(test)
test_snapshot_rejects_missing_and_duplicate_windows :: proc(t: ^testing.T) {
	s: Snapshot
	testing.expect(t, !finish_snapshot(&s, 0))
	s.window_count = 2
	s.windows[0] = percent_window(.Primary, 99_999_999)
	s.windows[1] = percent_window(.Primary, 100_000_000)
	testing.expect(t, !finish_snapshot(&s, 0))
	s.windows[1].name = .Secondary
	testing.expect(t, finish_snapshot(&s, 0) && s.any_limit_hit)
	testing.expect(t, s.windows[0].remaining_percent.value == 1 && !s.windows[0].hit)
}

@(test)
test_credit_reset_and_freshness_boundaries :: proc(t: ^testing.T) {
	s := Snapshot{observed_ms = 100, received_ms = 200}
	s.credits = Credits{present = true, unit = .USD, reset_ms = {present = true, value = 201}}
	testing.expect(t, finish_snapshot(&s, 100) && s.freshness == .Fresh)
	testing.expect(t, s.earliest_reset_ms.present && s.earliest_reset_ms.value == 201)
	testing.expect(t, finish_snapshot(&s, 99) && s.freshness == .Stale)
	s.credits.reset_ms.value = 0
	testing.expect(t, finish_snapshot(&s, 100) && s.freshness == .Stale && s.earliest_reset_ms.present && s.earliest_reset_ms.value == 0)
}

@(test)
test_relative_reset_bounds :: proc(t: ^testing.T) {
	v, ok := relative_reset(1700000000000, 60)
	testing.expect(t, ok && v == 1700000060000)
	v, ok = relative_reset(0, 0)
	testing.expect(t, ok && v == 0)
	_, ok = relative_reset(253402300799999, 1)
	testing.expect(t, !ok)
	_, ok = seconds_to_ms(max(u64))
	testing.expect(t, !ok)
}

@(test)
test_snapshot_freshness_and_unknown_reset :: proc(t: ^testing.T) {
	s := Snapshot{observed_ms = 100, received_ms = 200, window_count = 2}
	s.windows[0] = percent_window(.Five_Hour, 0)
	s.windows[1] = percent_window(.Seven_Day, 125_000_000)
	s.windows[1].reset_ms = {present = true, value = 201}
	testing.expect(t, finish_snapshot(&s, 100) && s.freshness == .Fresh && s.any_limit_hit)
	testing.expect(t, !s.windows[0].reset_ms.present && s.earliest_reset_ms.value == 201)
	s.windows[1].reset_ms.value = 200
	testing.expect(t, finish_snapshot(&s, 100) && s.freshness == .Stale && s.any_limit_hit)
	s.windows[1].reset_ms = {}
	s.key.source = .Session
	testing.expect(t, finish_snapshot(&s, 100) && s.freshness == .Stale && !s.earliest_reset_ms.present)
	s.observed_ms = 201
	testing.expect(t, !finish_snapshot(&s, 100))
}

@(test)
test_ratio_rounding_and_bounds :: proc(t: ^testing.T) {
	v, ok := ratio_percent(1, 3)
	testing.expect(t, ok && v == 33_333_333)
	v, ok = ratio_percent(2, 3)
	testing.expect(t, ok && v == 66_666_667)
	v, ok = ratio_percent(999_999_999, 1_000_000_000)
	testing.expect(t, ok && v == 100_000_000) // exact ratio remains below exhaustion
	_, ok = ratio_percent(1, 0)
	testing.expect(t, !ok)
	_, ok = ratio_percent(max(u64), 1)
	testing.expect(t, !ok)
}

@(test)
test_observation_matching_and_session_requirement :: proc(t: ^testing.T) {
	v, ok := observation(200, {}, {}, false)
	testing.expect(t, ok && v == 200)
	_, ok = observation(200, {}, {}, true)
	testing.expect(t, !ok)
	v, ok = observation(200, {present = true, value = 0}, {present = true, value = 0}, true)
	testing.expect(t, ok && v == 0)
	_, ok = observation(200, {present = true, value = 100}, {present = true, value = 101}, false)
	testing.expect(t, !ok)
	_, ok = observation(200, {present = true, value = 201}, {}, false)
	testing.expect(t, !ok)
}

@(test)
test_credit_window_preserves_exact_exhaustion :: proc(t: ^testing.T) {
	w, c, ok := credit_window(999_999_999, 1_000_000_000, {})
	testing.expect(t, ok && !w.hit && w.used_percent.value == 100_000_000 && c.balance.value == 1)
	w, c, ok = credit_window(0, 0, {})
	testing.expect(t, ok && w.hit && w.used_percent.value == 100_000_000 && !c.used_percent.present)
	w, c, ok = credit_window(0, 0, {true, 7_000_000})
	testing.expect(t, ok && w.hit && c.used_percent.value == 7_000_000)
}
