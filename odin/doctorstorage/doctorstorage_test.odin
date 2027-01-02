#+test
package doctorstorage

import "core:testing"

@(test)
test_scope_selection :: proc(t: ^testing.T) {
	testing.expect(t, selected(.User, .User) && !selected(.User, .Project))
	testing.expect(t, selected(.Project, .Project) && !selected(.Project, .User))
	testing.expect(t, selected(.All, .User) && selected(.All, .Project))
}

@(test)
test_charge_boundaries :: proc(t: ^testing.T) {
	left, cut := charge(64, 1)
	testing.expect(t, left == 0 && cut == .None)
	left, cut = charge(65, 1)
	testing.expect(t, left == 1 && cut == .Depth_Cutoff)
	left, cut = charge(0, 0)
	testing.expect(t, left == 0 && cut == .Visit_Cutoff)
	testing.expect(t, admits(MAX_ROWS - 1, 1, MAX_ROWS) && !admits(MAX_ROWS, 1, MAX_ROWS))
	testing.expect(t, admits(MAX_OWNED_BYTES - 5, 5, MAX_OWNED_BYTES) && !admits(MAX_OWNED_BYTES - 5, 6, MAX_OWNED_BYTES))
}

@(test)
test_rank_sums_all_and_orders_ties :: proc(t: ^testing.T) {
	rows := [4]Row{{"/r/b", 3, 0}, {"/r/a-b", 20, 1}, {"/r/a/b", 20, 2}, {"/r/b", 3, 3}}
	total, ok := rank(rows[:])
	testing.expect(t, ok && total == 46)
	testing.expect_value(t, rows[0].path, "/r/a/b")
	testing.expect_value(t, rows[1].path, "/r/a-b")
	testing.expect(t, rows[2].ordinal == 0 && rows[3].ordinal == 3)
	testing.expect_value(t, visible_count(0, 4), 0)
	testing.expect_value(t, visible_count(1, 4), 1)
	testing.expect_value(t, visible_count(max(u64), 4), 4)
}

@(test)
test_rank_refuses_overflow :: proc(t: ^testing.T) {
	rows := [2]Row{{"a", max(u64), 0}, {"b", 1, 1}}
	_, ok := rank(rows[:])
	testing.expect(t, !ok)
	sum, fits := add_bytes(max(u64) - 1, 1)
	testing.expect(t, fits && sum == max(u64))
}

@(test)
test_path_components :: proc(t: ^testing.T) {
	testing.expect_value(t, path_compare("a//b", "a/./b"), 0)
	testing.expect(t, path_compare("/z", "a") < 0)
	testing.expect(t, path_compare("./a", "a") < 0)
	testing.expect(t, path_compare("A", "a") < 0)
	testing.expect(t, path_compare("/a", "/a/b") < 0)
}

@(test)
test_top_grammar :: proc(t: ^testing.T) {
	for text in ([]string{"", "+", "-1", " 1", "1 ", "0x1", "1_0", "18446744073709551616"}) {
		_, ok := parse_top(text)
		testing.expectf(t, !ok, "%q admitted", text)
	}
	v, ok := parse_top("+007")
	testing.expect(t, ok && v == 7)
	v, ok = parse_top("18446744073709551615")
	testing.expect(t, ok && v == max(u64))
}

@(test)
test_bubblewrap_and_nesting :: proc(t: ^testing.T) {
	testing.expect(t, !bubblewrap_supported("bubblewrap 0.9.0\n"))
	testing.expect(t, bubblewrap_supported("bubblewrap 0.13.1\n"))
	testing.expect(t, bubblewrap_supported("bubblewrap 1.0.0"))
	testing.expect(t, !bubblewrap_supported("bubblewrap 0.13"))
	deep: [MAX_JSON_NESTING + 1]u8
	for &c in deep {c = '['}
	testing.expect(t, !nesting_admitted(deep[:]))
	testing.expect(t, nesting_admitted(deep[:MAX_JSON_NESTING]))
}
