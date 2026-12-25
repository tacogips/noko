#+test
package workdetail

import "core:testing"

@(test)
profiles_own_exactly_one_root :: proc(t: ^testing.T) {
	p, ok := profile_parse("show")
	testing.expect(t, ok && p == .Show)
	p, ok = profile_parse("lanes")
	testing.expect(t, ok && p == .Lanes)
	for bad in ([]string{"", "Show", "list", "show ", "both", "show,lanes", "local"}) {
		_, valid := profile_parse(bad)
		testing.expectf(t, !valid, "%q parsed", bad)
	}
	testing.expect(t, root_matches(.Show, "workShow") && !root_matches(.Show, "workLanes"))
	testing.expect(t, root_matches(.Lanes, "workLanes") && !root_matches(.Lanes, "workShow"))
	testing.expect(t, !root_matches(.Show, "workList") && !root_matches(.Lanes, ""))
	testing.expect(t, admit(.Show, true, true, "workShow") && !admit(.Show, true, true, "workLanes"))
	testing.expect(t, !admit(.Lanes, false, true, "workLanes") && !admit(.Lanes, true, false, "workLanes"))
}

@(test)
version_text_is_canonical_decimal_u64 :: proc(t: ^testing.T) {
	v, ok := parse_u64("0")
	testing.expect(t, ok && v == 0)
	v, ok = parse_u64("18446744073709551615")
	testing.expect(t, ok && v == max(u64))
	for bad in ([]string{"", "00", "01", "-1", "+1", "1 ", " 1", "1.0", "0x1", "18446744073709551616", "99999999999999999999", "100000000000000000000", "١"}) {
		_, valid := parse_u64(bad)
		testing.expectf(t, !valid, "%q parsed", bad)
	}
	testing.expect(t, guard_ok(false, 0, 9) && guard_ok(true, 9, 9) && !guard_ok(true, 8, 9) && !guard_ok(true, 10, 9))
	testing.expect(t, guard_present_ok(0, false) && guard_present_ok(3, true) && !guard_present_ok(3, false))
}

@(test)
pages_are_take_drop_with_exact_truncation :: proc(t: ^testing.T) {
	testing.expect(t, page_ok(0, 1) && page_ok(5, 6) && page_ok(max(i64), 6))
	testing.expect(t, !page_ok(-1, 1) && !page_ok(0, 0) && !page_ok(0, 7) && !page_ok(0, -1) && !page_ok(0, max(i64)))
	cases := [?]struct {
		offset, limit: i64,
		total:         int,
		start, shown:  int,
		truncated:     bool,
	} {
		{0, 6, 0, 0, 0, false},
		{0, 6, 6, 0, 6, false}, // exact end is not truncated
		{0, 6, 7, 0, 6, true},
		{0, 2, 3, 0, 2, true},
		{2, 2, 3, 2, 1, false},
		{3, 2, 3, 3, 0, false}, // at the end
		{9, 6, 3, 3, 0, false}, // past the end succeeds empty
		{max(i64), 6, 3, 3, 0, false},
		{1, 6, 7, 1, 6, false},
		{0, 1, 1, 0, 1, false},
	}
	for c in cases {
		pg := slice_of(c.offset, c.limit, c.total)
		testing.expect_value(t, pg, Page{start = c.start, shown = c.shown, total = c.total, truncated = c.truncated})
	}
	testing.expect_value(t, slice_of(0, 7, 3), Page{})
	testing.expect_value(t, slice_of(-1, 3, 3), Page{})
	testing.expect_value(t, slice_of(0, 3, -1), Page{})
}

@(test)
grant_needs_every_condition :: proc(t: ^testing.T) {
	testing.expect(t, grant(.Show, true, true, true, "workShow", 0, 2, false, true, true, 0))
	testing.expect(t, grant(.Lanes, true, true, true, "workLanes", 6, 6, true, true, true, 0))
	testing.expect(t, !grant(.Lanes, true, true, true, "workShow", 0, 6, false, true, true, 0))
	testing.expect(t, !grant(.Show, true, true, true, "workLanes", 0, 6, false, true, true, 0))
	testing.expect(t, !grant(.Show, false, true, true, "workShow", 0, 2, false, true, true, 0))
	testing.expect(t, !grant(.Show, true, false, true, "workShow", 0, 2, false, true, true, 0))
	testing.expect(t, !grant(.Show, true, true, false, "workShow", 0, 2, false, true, true, 0))
	testing.expect(t, !grant(.Show, true, true, true, "workShow", 0, 7, false, true, true, 0))
	testing.expect(t, !grant(.Show, true, true, true, "workShow", -1, 2, false, true, true, 0))
	testing.expect(t, !grant(.Show, true, true, true, "workShow", 1, 2, false, true, true, 0))
	testing.expect(t, !grant(.Show, true, true, true, "workShow", 0, 2, false, false, true, 0))
	testing.expect(t, !grant(.Show, true, true, true, "workShow", 0, 2, false, true, false, 0))
	testing.expect(t, !grant(.Show, true, true, true, "workShow", 0, 2, false, true, true, 1))
}
