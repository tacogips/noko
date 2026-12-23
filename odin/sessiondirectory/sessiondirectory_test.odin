#+test
package sessiondirectory

import "core:testing"

@(private = "file")
row :: proc(id, start: u64, workflow: string, status := Status.Completed, boot: u8 = 0) -> Row {
	r := Row{run_id = id, start_ms = start, status = status}
	r.boot[0] = boot
	_ = row_set_workflow(&r, workflow)
	return r
}

@(private = "file")
expect_ids :: proc(t: ^testing.T, page: Page, want: []u64, loc := #caller_location) {
	testing.expect_value(t, page.count, len(want), loc = loc)
	for id, i in want {
		testing.expect_value(t, page.items[i].run_id, id, loc = loc)
	}
	for i in page.count ..< MAX_PAGE {
		testing.expect(t, page.items[i] == Item{}, loc = loc)
	}
}

@(test)
equal_starts_order_by_numeric_id_and_latest_is_the_head :: proc(t: ^testing.T) {
	rows := []Row{row(10, 5, "a"), row(2, 5, "a"), row(3, 4, "a"), row(7, 9, "b")}
	page, reason := select(rows, {op = .List, limit = 10})
	testing.expect_value(t, reason, Reason.None)
	expect_ids(t, page, {7, 2, 10, 3})
	latest, why := select(rows, {op = .Latest, workflow = "a"})
	testing.expect_value(t, why, Reason.None)
	expect_ids(t, latest, {2})
}

@(test)
filters_apply_before_the_limit_and_cursors_are_exclusive :: proc(t: ^testing.T) {
	rows := []Row{row(1, 9, "b"), row(2, 8, "a", .Failed), row(3, 7, "a"), row(4, 6, "a"), row(5, 5, "A")}
	page, reason := select(rows, {op = .List, workflow = "a", limit = 2})
	testing.expect_value(t, reason, Reason.None)
	expect_ids(t, page, {2, 3})
	rest, _ := select(rows, {op = .List, workflow = "a", limit = 2, after = 3})
	expect_ids(t, rest, {4})
	done, end := select(rows, {op = .List, workflow = "a", limit = 2, after = 4})
	testing.expect_value(t, end, Reason.None)
	expect_ids(t, done, {})
	failed, _ := select(rows, {op = .List, status = .Failed, limit = 10})
	expect_ids(t, failed, {2})
	zero, z := select(rows, {op = .List, limit = 0})
	testing.expect_value(t, z, Reason.None)
	expect_ids(t, zero, {})
	for cursor in ([]u64{1, 99}) {
		gone, why := select(rows, {op = .List, workflow = "a", limit = 0, after = cursor})
		testing.expect_value(t, why, Reason.Unavailable)
		expect_ids(t, gone, {})
	}
}

@(test)
boots_group_rows_and_latest_refuses_more_than_one :: proc(t: ^testing.T) {
	rows := []Row{row(1, 100, "a", boot = 2), row(2, 1, "a", boot = 1), row(3, 2, "b", boot = 1)}
	page, reason := select(rows, {op = .List, limit = 10})
	testing.expect_value(t, reason, Reason.None)
	expect_ids(t, page, {3, 2, 1})
	_, why := select(rows, {op = .Latest})
	testing.expect_value(t, why, Reason.Unavailable)
	one, ok := select(rows, {op = .Latest, workflow = "b"})
	testing.expect_value(t, ok, Reason.None)
	expect_ids(t, one, {3})
	none, empty := select(rows, {op = .Latest, workflow = "c"})
	testing.expect_value(t, empty, Reason.None)
	expect_ids(t, none, {})
}

@(test)
typed_requests_and_bad_row_sets_are_refused :: proc(t: ^testing.T) {
	rows := []Row{row(1, 1, "a")}
	bad := []Request {
		{op = .List, limit = -1},
		{op = .List, limit = MAX_PAGE + 1},
		{op = .List, limit = 1, workflow = ""},
		{op = .List, limit = 1, workflow = "a..b"},
		{op = .List, limit = 1, workflow = ".a"},
		{op = .Latest, limit = 1},
		{op = .Latest, after = 1},
		{op = .Latest, status = .Completed},
	}
	for req in bad {
		page, reason := select(rows, req)
		testing.expect_value(t, reason, Reason.Invalid)
		expect_ids(t, page, {})
	}
	_, duplicate := select([]Row{row(1, 1, "a"), row(1, 2, "a")}, {op = .List, limit = 1})
	testing.expect_value(t, duplicate, Reason.Unavailable)
	many: [MAX_ROWS + 1]Row
	_, capacity := select(many[:], {op = .List, limit = 1})
	testing.expect_value(t, capacity, Reason.Capacity)
}

@(test)
a_rejected_scan_publishes_nothing :: proc(t: ^testing.T) {
	storage: [2]Row
	scan := Scan{rows = storage[:]}
	testing.expect(t, scan_confirm(&scan, row(1, 1, "a")))
	page, reason := scan_select(&scan, {op = .List, limit = 1})
	testing.expect_value(t, reason, Reason.None)
	expect_ids(t, page, {1})
	scan_reject(&scan)
	refused, why := scan_select(&scan, {op = .List, limit = 1})
	testing.expect_value(t, why, Reason.Unavailable)
	expect_ids(t, refused, {})
	testing.expect(t, !scan_confirm(&scan, row(2, 2, "a")))
}

@(test)
status_and_workflow_spellings_are_closed :: proc(t: ^testing.T) {
	for status in Status {
		parsed, ok := status_parse(status_name(status))
		testing.expect(t, ok && parsed == status)
	}
	for text in ([]string{"", "Completed", "created", "running", "suspended"}) {
		_, ok := status_parse(text)
		testing.expect(t, !ok)
	}
	long: [MAX_WORKFLOW + 1]u8
	for &c in long {c = 'a'}
	testing.expect(t, workflow_ok(string(long[:MAX_WORKFLOW])) && !workflow_ok(string(long[:])))
	testing.expect(t, workflow_ok("A.b-c_1") && !workflow_ok("a/b") && !workflow_ok("a b") && !workflow_ok("-a"))
}
