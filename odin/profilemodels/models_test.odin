#+test
package profilemodels

import "core:strings"
import "core:testing"

@(test)
test_rules_accept_and_refuse_literal_tables :: proc(t: ^testing.T) {
	Row :: struct {
		s:                 string,
		open, pi, segment: bool,
	}
	rows := []Row {
		{"a", true, false, true},
		{"a/b", true, true, true},
		{"a/b/c", true, true, true},
		{"a//b", true, true, true},
		{"/a", true, false, true},
		{"a/", true, false, true},
		{".", true, false, false},
		{"..", true, false, false},
		{"...", true, false, true},
		{"a/..", true, true, true},
		{"a/b@2025[1m]", true, true, true},
		{"-a", false, false, false},
		{"-a/b", false, false, false},
		{"a b", false, false, false},
		{"", false, false, false},
	}
	for r in rows {
		testing.expectf(t, valid(r.s, .Open) == r.open, "open %q", r.s)
		testing.expectf(t, valid(r.s, .Pi) == r.pi, "pi %q", r.s)
		testing.expectf(t, valid(r.s, .Segment) == r.segment, "segment %q", r.s)
	}
	long := strings.concatenate({"v/", strings.repeat("m", 255, context.temp_allocator)}, context.temp_allocator)
	for rule in Rule {
		testing.expectf(t, valid(long[:256], rule), "256 bytes %v", rule)
		testing.expectf(t, !valid(long[:257], rule), "257 bytes %v", rule)
		testing.expectf(t, !valid("", rule), "empty %v", rule)
	}
	testing.expect_value(t, rule_text(.Open), "1 to 256 visible ASCII bytes without spaces, not starting with '-'")
	testing.expect_value(t, rule_text(.Pi), "1 to 256 visible ASCII bytes without spaces, not starting with '-', as PROVIDER/MODEL")
	testing.expect_value(t, rule_text(.Segment), "1 to 256 visible ASCII bytes without spaces, not starting with '-', and not . or ..")
}

@(test)
test_every_byte_value_first_and_later :: proc(t: ^testing.T) {
	first_count, later_count := 0, 0
	for v in 0 ..= 255 {
		later := [2]u8{'a', u8(v)}
		first := [2]u8{u8(v), 'a'}
		visible := v >= 0x21 && v <= 0x7e
		testing.expectf(t, valid(string(later[:]), .Open) == visible, "later %d", v)
		testing.expectf(t, valid(string(first[:]), .Open) == (visible && v != '-'), "first %d", v)
		if valid(string(first[:]), .Open) {first_count += 1}
		if valid(string(later[:]), .Open) {later_count += 1}
	}
	testing.expect_value(t, first_count, 93)
	testing.expect_value(t, later_count, 94)
}
