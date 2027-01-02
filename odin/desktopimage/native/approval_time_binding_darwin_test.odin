#+test

#+build darwin
package imagenative

import dd "../../desktopdelivery"
import "core:testing"

@(private = "file")
BRACKET_TEST_EPOCH :: Channel_Epoch{0 = 0x81, 8 = 0x20, 15 = 0x40}

@(private = "file")
bracket_test_readings :: proc(prior, before, owner, after: u64) -> Channel_Bracket {
	return {
		prior = {BRACKET_TEST_EPOCH, prior},
		before = {BRACKET_TEST_EPOCH, before},
		owner = {BRACKET_TEST_EPOCH, owner},
		after = {BRACKET_TEST_EPOCH, after},
	}
}

@(test)
approval_time_bracket_accepts_positive_ties_and_unsigned_extremes :: proc(t: ^testing.T) {
	cases := [?]struct {prior, before, owner, after, sample, deadline, overall: u64} {
		{10, 20, 30, 40, 30, 50, 60},
		{20, 20, 30, 40, 30, 50, 60},
		{10, 30, 30, 40, 30, 50, 60},
		{10, 20, 30, 30, 30, 50, 60},
		{1, 1, 1, 1, 1, 2, 2},
		{1, (1 << 63) - 1, 1 << 63, max(u64) - 1, 1 << 63, max(u64), max(u64)},
		{max(u64) - 1, max(u64) - 1, max(u64) - 1, max(u64) - 1, max(u64) - 1, max(u64), max(u64)},
	}
	for c in cases {
		b := bracket_test_readings(c.prior, c.before, c.owner, c.after)
		testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, b, c.sample, c.deadline, c.overall), .None)
	}
}

@(test)
approval_time_bracket_rejects_missing_and_changed_epochs :: proc(t: ^testing.T) {
	valid := bracket_test_readings(10, 20, 30, 40)
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, valid, 30, 50, 60), .None)
	other := Channel_Epoch{0 = 0x81, 8 = 0x20, 15 = 0x41}
	for epoch in ([2]Channel_Epoch{{}, other}) {
		testing.expect_value(t, compare_bracket2(epoch, valid, 30, 50, 60), .Authority)
		b := valid
		b.prior.epoch = epoch
		testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, b, 30, 50, 60), .Authority)
		b = valid
		b.before.epoch = epoch
		testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, b, 30, 50, 60), .Authority)
		b = valid
		b.owner.epoch = epoch
		testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, b, 30, 50, 60), .Authority)
		b = valid
		b.after.epoch = epoch
		testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, b, 30, 50, 60), .Authority)
	}
	zero_epoch := Channel_Bracket{{{}, 10}, {{}, 20}, {{}, 30}, {{}, 40}}
	testing.expect_value(t, compare_bracket2({}, zero_epoch, 30, 50, 60), .Authority)
}

@(test)
approval_time_bracket_rejects_zero_inversions_and_unbound_samples :: proc(t: ^testing.T) {
	// Each adjacent inversion leaves the other ordering edges valid.
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, bracket_test_readings(0, 20, 30, 40), 30, 50, 60), .Authority)
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, bracket_test_readings(21, 20, 30, 40), 30, 50, 60), .Authority)
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, bracket_test_readings(10, 31, 30, 40), 30, 50, 60), .Authority)
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, bracket_test_readings(10, 20, 30, 29), 30, 50, 60), .Authority)
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, bracket_test_readings(0, 0, 0, 0), 0, 50, 60), .Authority)
	valid := bracket_test_readings(10, 20, 30, 40)
	// The positive stale and future samples are both inside the local bracket.
	for sample in ([3]u64{0, 29, 31}) {
		testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, valid, sample, 50, 60), .Authority)
	}
	testing.expect_value(t, compare_bracket2({}, {}, 0, 0, 0), .Authority)
}

@(test)
approval_time_bracket_rejects_each_deadline_boundary :: proc(t: ^testing.T) {
	valid := bracket_test_readings(10, 20, 30, 40)
	cases := [?]struct {deadline, overall: u64, err: dd.Error} {
		{41, 41, .None},
		{40, 60, .Timeout},
		{39, 60, .Timeout},
		{0, 60, .Timeout},
		// A later grant deadline isolates the overall-expiry check.
		{50, 40, .Timeout},
		{50, 39, .Timeout},
		{50, 0, .Timeout},
		{40, 40, .Timeout},
		{51, 50, .Authority},
	}
	for c in cases {
		testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, valid, 30, c.deadline, c.overall), c.err)
	}
	max_reading := bracket_test_readings(10, 20, 30, max(u64))
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, max_reading, 30, max(u64), max(u64)), .Timeout)
	last_reading := bracket_test_readings(10, 20, 30, max(u64) - 1)
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, last_reading, 30, max(u64), max(u64) - 1), .Timeout)
	max_owner := bracket_test_readings(10, 20, max(u64), max(u64) - 1)
	testing.expect_value(t, compare_bracket2(BRACKET_TEST_EPOCH, max_owner, max(u64), max(u64), max(u64)), .Authority)
}
