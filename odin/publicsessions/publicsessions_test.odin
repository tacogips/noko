#+test
package publicsessions

import "core:testing"

@(private = "file")
row :: proc(id, start: u64, status: Status, workflow := "a", boot: u8 = 0) -> Row {
	r := Row{run_id = id, start_ms = start, status = status}
	r.boot[0] = boot
	_ = row_set_workflow(&r, workflow)
	return r
}

@(test)
lifecycle_follows_cause_revision_and_wait :: proc(t: ^testing.T) {
	expect :: proc(t: ^testing.T, facts: Facts, want: Status, loc := #caller_location) {
		got, ok := lifecycle_status(facts)
		testing.expect(t, ok, loc = loc)
		testing.expect_value(t, got, want, loc = loc)
	}
	expect(t, {revision = 1}, .Created)
	expect(t, {revision = 1, wait_pending = true}, .Created)
	expect(t, {revision = 2}, .Running)
	expect(t, {revision = 2, wait_pending = true}, .Paused)
	expect(t, {cause = .Succeeded, revision = 3}, .Completed)
	expect(t, {cause = .Cancelled, revision = 3}, .Cancelled)
	for cause in ([]Cause{.Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory}) {
		expect(t, {cause = cause, revision = 3}, .Failed)
		testing.expect(t, failure_kind(cause) != "")
	}
	_, ok := lifecycle_status({})
	testing.expect(t, !ok)
	testing.expect_value(t, failure_kind(.Succeeded), "")
	testing.expect_value(t, failure_kind(.Step_Limit), "maxStepsExceeded")
}

@(test)
filters_accept_only_the_legacy_spellings :: proc(t: ^testing.T) {
	for status in Status {
		filter, ok := filter_parse(status_name(status))
		testing.expect(t, ok && filter == Filter{status})
	}
	nonterminal, ok := filter_parse("nonterminal")
	testing.expect(t, ok && nonterminal == NONTERMINAL_STATUSES)
	suspended, known := filter_parse("suspended")
	testing.expect(t, known && suspended == Filter{.Paused})
	for text in ([]string{"", "Running", " running", "running ", "succeeded", "waiting"}) {
		_, accepted := filter_parse(text)
		testing.expect(t, !accepted)
	}
}

@(test)
selection_filters_orders_and_cuts :: proc(t: ^testing.T) {
	rows := []Row{row(1, 5, .Failed), row(2, 9, .Running), row(3, 9, .Paused), row(4, 1, .Created, "b"), row(5, 99, .Running, boot = 1)}
	page, ok := select(rows, {limit = 10})
	testing.expect(t, ok && page.count == 5)
	for id, i in ([]u64{2, 3, 1, 4, 5}) {
		testing.expect_value(t, page.items[i].run_id, id)
	}
	cut, _ := select(rows, {filter = NONTERMINAL_STATUSES, limit = 2})
	testing.expect(t, cut.count == 2 && cut.items[0].run_id == 2 && cut.items[1].run_id == 3)
	named, _ := select(rows, {workflow = "b", limit = 10})
	testing.expect(t, named.count == 1 && named.items[0].run_id == 4)
	_, refused := select(rows, {limit = 65})
	testing.expect(t, !refused)
	_, duplicate := select([]Row{row(1, 1, .Failed), row(1, 2, .Failed)}, {limit = 1})
	testing.expect(t, !duplicate)
}

@(test)
trail_tracks_replacement_wait_and_terminal_attempts :: proc(t: ^testing.T) {
	trail := new(Trail)
	defer free(trail)
	trail_issue(trail, 1, 7)
	step, open := trail_current(trail)
	testing.expect(t, open && step == 7 && trail.count == 0)
	trail_dispatch(trail, 1, 7, 1)
	trail_issue(trail, 1, 7)
	trail_dispatch(trail, 1, 7, 2)
	testing.expect(t, trail.count == 2 && trail.attempts[0].status == .Failed && trail.attempts[1].status == .Running)
	trail_close(trail, 1, .Completed)
	testing.expect_value(t, trail.attempts[1].status, Exec_Status.Completed)
	_, open = trail_current(trail)
	testing.expect(t, !open)
	trail_issue(trail, 2, 3)
	trail_park(trail, 2)
	testing.expect_value(t, trail.parked, u32(2))
	trail_answer(trail)
	trail_dispatch(trail, 2, 3, 3)
	trail_finish(trail, .Cancelled)
	testing.expect_value(t, trail.attempts[2].status, Exec_Status.Cancelled)
	_, open = trail_current(trail)
	testing.expect(t, !open && !trail.broken)
}

@(private = "file")
Links :: struct {
	parents: map[u64]u64,
}

@(private = "file")
link_parent :: proc(ctx: rawptr, id: u64) -> (u64, bool) {
	links := cast(^Links)ctx
	parent, found := links.parents[id]
	return parent, found
}

@(test)
root_resolution_refuses_cycles_gaps_and_depth :: proc(t: ^testing.T) {
	links: Links
	links.parents = make(map[u64]u64)
	defer delete(links.parents)
	links.parents[1], links.parents[2] = 0, 1
	root, ok := resolve_root(3, 2, link_parent, &links)
	testing.expect(t, ok && root == 1)
	alone, single := resolve_root(9, 0, link_parent, &links)
	testing.expect(t, single && alone == 9)
	_, self := resolve_root(2, 2, link_parent, &links)
	testing.expect(t, !self)
	links.parents[4], links.parents[5] = 5, 4
	_, cycle := resolve_root(6, 4, link_parent, &links)
	testing.expect(t, !cycle)
	_, missing := resolve_root(7, 100, link_parent, &links)
	testing.expect(t, !missing)
	for id in u64(200) ..= 264 {
		links.parents[id] = id + 1
	}
	links.parents[265] = 0
	_, deep := resolve_root(199, 200, link_parent, &links)
	testing.expect(t, !deep)
}

@(test)
rollup_orders_children_and_cuts_cycles_and_caps :: proc(t: ^testing.T) {
	nodes := []Child {
		{id = 3, parent = 1, start_ms = 20},
		{id = 2, parent = 1, start_ms = 10},
		{id = 4, parent = 2, start_ms = 30},
		{id = 1, parent = 4},
	}
	out: [8]Entry
	all, ok := rollup(nodes, 1, ROLLUP_DEFAULT_LIMIT, out[:])
	testing.expect(t, ok && all.count == 4 && !all.truncated)
	for id, i in ([]u64{1, 2, 4, 3}) {
		testing.expect_value(t, out[i].id, id)
	}
	testing.expect(t, out[2].above == 1 && out[3].above == 0)
	cut, _ := rollup(nodes, 1, 2, out[:])
	testing.expect(t, cut.count == 2 && cut.truncated)
	testing.expect(t, out[0].truncated_children && out[1].truncated_children)
	_, zero := rollup(nodes, 1, 0, out[:])
	testing.expect(t, !zero)

	chain: [ROLLUP_MAX_DEPTH + 2]Child
	for &c, i in chain {
		c = {id = u64(i + 2), parent = u64(i + 1)}
	}
	deep: [ROLLUP_MAX_DEPTH + 3]Entry
	walked, _ := rollup(chain[:], 1, ROLLUP_DEFAULT_LIMIT, deep[:])
	testing.expect(t, walked.count == ROLLUP_MAX_DEPTH + 1 && walked.truncated)
	testing.expect(t, deep[ROLLUP_MAX_DEPTH].truncated_children)
}

@(test)
rollup_limit_1000_and_1001 :: proc(t: ^testing.T) {
	limit :: 1000
	for fixture in ([]struct {
		last_id: u64,
		duplicates: bool,
		truncated: bool,
	}{
		{last_id = 1000},
		{last_id = 1001, truncated = true},
		{last_id = 1000, duplicates = true},
	}) {
		nodes: [1001]Child
		child_count := int(fixture.last_id) - 1
		// Keep boot and start_ms tied so sorting has to break ties by ID.
		for i in 0 ..< child_count {
			nodes[i] = {id = fixture.last_id - u64(i), parent = 1}
		}
		if fixture.duplicates {
			// After sorting, one duplicate is seen before capacity and one at capacity.
			nodes[child_count] = {id = fixture.last_id, parent = 1}
			nodes[child_count + 1] = {id = 500, parent = 1}
			child_count += 2
		}

		out: [limit]Entry
		result, ok := rollup(nodes[:child_count], 1, limit, out[:])
		testing.expect(t, ok)
		testing.expect_value(t, result, Rollup{count = limit, truncated = fixture.truncated})
		testing.expect_value(t, out[0], Entry{id = 1, above = -1, truncated_children = fixture.truncated})
		for i in 1 ..< len(out) {
			testing.expect_value(t, out[i], Entry{id = u64(i + 1), above = 0, depth = 1})
		}
	}
}
