package profilemodels

import "core:strings"
import "core:testing"

@(test)
test_rules_accept_and_refuse_literal_tables :: proc(t: ^testing.T) {
	Row :: struct {
		s:                                             string,
		open, restricted, cursor, pi, segment: bool,
	}
	rows := []Row {
		{"fake-1", true, true, true, false, true},
		{"Fake.model_1:x-2", true, true, false, false, false},
		{"Fake.model_1-2", true, true, true, false, true},
		{"vend/fake:x", true, false, false, true, false},
		{"vend/fake@1:free[x]", true, false, false, false, false},
		{"vend/a/b", true, false, false, false, false},
		{"/a", true, false, false, false, false},
		{"a/", true, false, false, false, false},
		{"-fake", false, false, false, false, true},
		{"-a/b", false, false, false, false, false},
		{".fake", true, false, false, false, true},
		{".", true, false, false, false, false},
		{"..", true, false, false, false, false},
		{"fake model", false, false, false, false, false},
		{"", false, false, false, false, false},
	}
	for r in rows {
		testing.expectf(t, valid(r.s, .Open) == r.open, "open %q", r.s)
		testing.expectf(t, valid(r.s, .Restricted) == r.restricted, "restricted %q", r.s)
		testing.expectf(t, valid(r.s, .Cursor) == r.cursor, "cursor %q", r.s)
		testing.expectf(t, valid(r.s, .Pi) == r.pi, "pi %q", r.s)
		testing.expectf(t, valid(r.s, .Segment) == r.segment, "segment %q", r.s)
	}
	long := strings.repeat("a", MAX_BYTES + 1, context.temp_allocator)
	for rule in ([]Rule{.Open, .Restricted, .Cursor, .Segment}) {
		testing.expect(t, valid(long[:MAX_BYTES], rule))
		testing.expect(t, !valid(long, rule))
	}
}

@(test)
test_every_byte_value_first_and_later :: proc(t: ^testing.T) {
	for v in 0 ..= 255 {
		b := [2]u8{'a', u8(v)}
		first := [2]u8{u8(v), 'a'}
		is_alnum := (v >= 'a' && v <= 'z') || (v >= 'A' && v <= 'Z') || (v >= '0' && v <= '9')
		visible := v >= 0x21 && v <= 0x7e
		testing.expectf(t, valid(string(b[:]), .Open) == visible, "open later %d", v)
		testing.expectf(t, valid(string(first[:]), .Open) == (visible && v != '-'), "open first %d", v)
		later := is_alnum || v == '.' || v == '_' || v == ':' || v == '-'
		testing.expectf(t, valid(string(b[:]), .Restricted) == later, "restricted later %d", v)
		testing.expectf(t, valid(string(first[:]), .Restricted) == is_alnum, "restricted first %d", v)
		testing.expectf(t, valid(string(b[:]), .Cursor) == (later && v != ':'), "cursor later %d", v)
		testing.expectf(t, valid(string(first[:]), .Cursor) == is_alnum, "cursor first %d", v)
		testing.expectf(t, valid(string(b[:]), .Segment) == (later && v != ':'), "segment later %d", v)
	}
}
