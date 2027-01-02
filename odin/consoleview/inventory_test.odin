#+test
package consoleview

import "core:testing"

@(test)
visible_keys_ignore_hidden_rows_and_refuse_duplicates :: proc(t: ^testing.T) {
	out: [MAX_KEYS]int
	allow := []string{"b", "d"}
	testing.expect(t, allow_valid(allow) && allow_valid(nil))
	testing.expect(t, !allow_valid([]string{"b", "b"}) && !allow_valid([]string{"a b"}))
	n, ok := select_visible([]string{"b", "d"}, allow, out[:])
	testing.expect(t, ok && n == 2 && out[0] == 0 && out[1] == 1)
	n, ok = select_visible([]string{"a", "b", "c", "d", "e"}, allow, out[:])
	testing.expect(t, ok && n == 2 && out[0] == 1 && out[1] == 3)
	_, ok = select_visible([]string{"a", "a", "b"}, allow, out[:])
	testing.expect(t, !ok)
	_, ok = select_visible([]string{"d", "b"}, allow, out[:])
	testing.expect(t, !ok)
	n, ok = select_visible(nil, allow, out[:])
	testing.expect(t, ok && n == 0)
}

@(test)
pages_are_exclusive_bounded_and_report_overflow :: proc(t: ^testing.T) {
	keys := []string{"a", "c", "e"}
	from, to, more := page_bounds(keys, "", false, 2)
	testing.expect(t, from == 0 && to == 2 && more)
	from, to, more = page_bounds(keys, "c", true, 2)
	testing.expect(t, from == 2 && to == 3 && !more)
	// A cursor that names no key still compares by bytes.
	from, to, more = page_bounds(keys, "b", true, 1)
	testing.expect(t, from == 1 && to == 2 && more)
	from, to, more = page_bounds(keys, "z", true, 1)
	testing.expect(t, from == 3 && to == 3 && !more)
	from, to, more = page_bounds(keys, "", false, 3)
	testing.expect(t, from == 0 && to == 3 && !more)
	testing.expect(t, page_limit_ok(1) && page_limit_ok(MAX_KEYS))
	testing.expect(t, !page_limit_ok(0) && !page_limit_ok(MAX_KEYS + 1) && !page_limit_ok(-1))
}

@(test)
sessions_order_downwards_and_refuse_repeats :: proc(t: ^testing.T) {
	order: [4]int
	testing.expect(t, order_sessions([]u64{2, 9, 1, 5}, order[:]))
	testing.expect_value(t, order, [4]int{1, 3, 0, 2})
	testing.expect(t, !order_sessions([]u64{2, 9, 1, 2}, order[:]))
}

@(test)
workflow_records_of_one_key_must_be_identical :: proc(t: ^testing.T) {
	steps := []Step{{"s", "n", ""}}
	other := []Step{{"s", "m", ""}}
	a := Workflow{source_id = "src", workflow_id = "w", scope = "user", steps = steps}
	b := a
	testing.expect(t, workflow_equal(a, b))
	b.steps = other
	testing.expect(t, !workflow_equal(a, b))
	b = a
	b.scope = "project"
	testing.expect(t, !workflow_equal(a, b) && workflow_key_less(workflow_key(b), workflow_key(a)))
	edge := Transition{from = "s", to = "s"}
	twice := []Transition{edge, edge}
	a.transitions = twice
	testing.expect(t, !transitions_unique(a))
	a.transitions = twice[:1]
	testing.expect(t, transitions_unique(a))
}
