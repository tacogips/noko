#+test
package definitionedit

import "core:testing"

@(test)
moves_select_the_adjacent_owned_entry :: proc(t: ^testing.T) {
	branch := []i64{1, 2, 3}
	d := decide(branch, 2, 3, .Undo, {3, 3})
	testing.expect_value(t, d, Decision{.Applied, 1, 3, 2, 4})
	d = decide(branch, 1, 4, .Redo, {2, 4})
	testing.expect_value(t, d, Decision{.Applied, 2, 3, 3, 5})
}

@(test)
ends_and_stale_fences_change_nothing :: proc(t: ^testing.T) {
	branch := []i64{1, 2}
	testing.expect_value(t, decide(branch, 0, 3, .Undo, {1, 3}), Decision{.Empty, 0, 2, 1, 3})
	testing.expect_value(t, decide(branch, 1, 2, .Redo, {2, 2}), Decision{.Empty, 1, 2, 2, 2})
	// Equal content at a returned version cannot defeat a stale revision.
	testing.expect_value(t, decide(branch, 0, 3, .Redo, {1, 1}).status, Status.Stale)
	testing.expect_value(t, decide(branch, 0, 3, .Redo, {2, 3}).status, Status.Stale)
}

@(test)
update_drops_the_redo_suffix :: proc(t: ^testing.T) {
	branch := []i64{1, 2, 3}
	d := decide(branch, 0, 5, .Update, {1, 5})
	testing.expect_value(t, d, Decision{.Applied, 1, 2, 6, 6})
}

@(test)
limits_refuse_before_overflow :: proc(t: ^testing.T) {
	branch := []i64{1}
	testing.expect_value(t, decide(branch, 0, MAX_REVISION - 1, .Update, {1, MAX_REVISION - 1}).status, Status.Applied)
	testing.expect_value(t, decide(branch, 0, MAX_REVISION, .Update, {1, MAX_REVISION}).status, Status.Full)
	testing.expect_value(t, decide(branch, 1, 1, .Undo, {1, 1}).status, Status.Invalid)
	testing.expect_value(t, decide(nil, 0, 1, .Undo, {1, 1}).status, Status.Invalid)
	history_cases(t)
}

@(private = "file")
history_cases :: proc(t: ^testing.T) {
	stream := [8]History_Event{
		{"demo", 9, 5, .Force}, {"other", 8, 2, .Edit}, {"demo", 7, 4, .Retention},
		{"demo", 6, 3, .Restore}, {"demo", 5, 1, .Undo}, {"demo", 4, 2, .Redo},
		{"demo", 3, 2, .Edit}, {"demo", 2, 1, .Seed},
	}
	branch := [3]i64{1, 3, 4}
	want := [7]History_Row{
		{9, 5, .Force, false}, {7, 4, .Retention, true}, {6, 3, .Restore, true},
		{5, 1, .Undo, true}, {4, 2, .Redo, false}, {3, 2, .Edit, false}, {2, 1, .Seed, true},
	}
	marker := History_Row{-1, -2, .Force, true}
	out: [7]History_Row
	cases := [?]struct{key: string, members: []i64, index, limit, count: int}{
		{"demo", branch[:], 1, 1000, 7}, {"demo", branch[:], 1, 1, 1},
		{"demo", branch[:], 1, 2, 2}, {"demo", branch[:], 1, 0, 0},
		{"absent", branch[:], 1, 1000, 0}, {"demo", nil, 0, 1000, 7},
	}
	visited := 0
	for c in cases {
		for &row in out {row = marker}
		count, status := select_history(c.key, stream[:], c.members, c.index, c.limit, out[:])
		testing.expect_value(t, status, History_Status.Selected)
		testing.expect_value(t, count, c.count)
		for i in 0..<c.count {
			expected := want[i]
			if len(c.members) == 0 {expected.retained = false}
			testing.expect_value(t, out[i], expected)
		}
		for row in out[c.count:] {testing.expect_value(t, row, marker)}
		visited += 1
	}
	testing.expect_value(t, visited, 6)

	largest := [1]History_Event{{"demo", max(i64), 5, .Force}}
	count, status := select_history("demo", largest[:], branch[:], 1, 1, out[:1])
	testing.expect_value(t, status, History_Status.Selected)
	testing.expect_value(t, count, 1)
	testing.expect_value(t, out[0], History_Row{max(i64), 5, .Force, false})

	oversize: [65537]i64
	bad_stream := stream
	bad_stream[0].version = 0
	refusals := [?]struct{
		events: []History_Event, members: []i64, index, limit, capacity: int, want: History_Status,
	}{
		{stream[:], branch[:], 1, -1, 7, .Invalid_Limit},
		{stream[:], branch[:], 1, 1001, 7, .Invalid_Limit},
		{stream[:], branch[:], -1, 1, 7, .Invalid_Branch},
		{stream[:], branch[:], 3, 1, 7, .Invalid_Branch},
		{stream[:], nil, 1, 1, 7, .Invalid_Branch},
		{stream[:], oversize[:], 0, 1, 7, .Invalid_Branch},
		{stream[:], branch[:], 1, 3, 2, .Output_Too_Small},
		{stream[:], branch[:], -1, -1, 7, .Invalid_Limit},
		{bad_stream[:], branch[:], -1, 1, 7, .Invalid_Branch},
		{bad_stream[:], branch[:], 1, 1, 0, .Invalid_Stream},
	}
	visited = 0
	for c in refusals {
		for &row in out {row = marker}
		count, status = select_history("demo", c.events, c.members, c.index, c.limit, out[:c.capacity])
		testing.expect_value(t, status, c.want)
		testing.expect_value(t, count, 0)
		for row in out {testing.expect_value(t, row, marker)}
		visited += 1
	}
	for key in ([?]string{"demo", "other"}) {
		for bad in ([?]History_Event{{key, 9, 4, .Retention}, {key, 10, 4, .Retention},
			{key, 0, 4, .Retention}, {key, 7, 0, .Retention}}) {
			bad_stream = stream
			bad_stream[2] = bad
			for &row in out {row = marker}
			count, status = select_history("demo", bad_stream[:], branch[:], 1, 7, out[:])
			testing.expect_value(t, status, History_Status.Invalid_Stream)
			testing.expect_value(t, count, 0)
			for row in out {testing.expect_value(t, row, marker)}
			visited += 1
		}
	}
	testing.expect_value(t, visited, 18)
}

