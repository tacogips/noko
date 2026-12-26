#+test
#+build darwin
package gmail

// One page staged against the durable head and written. A setup step that
// fails stops the scenario and is never taken for a refused write.

import "core:strings"
import "core:testing"

// The head of key. On false it is empty and nothing may be built on it.
@(private)
loaded :: proc(t: ^testing.T, s: ^Store, key: string, loc := #caller_location) -> (Collection, bool) {
	c, found, st := store_load(s, key, context.allocator)
	ok := headed(t, found, st, loc)
	return c, ok
}

// Whether the head of key is there and in this state. False is already
// reported, and nothing may be built on the head.
@(private)
expect_state :: proc(t: ^testing.T, s: ^Store, key: string, gen: u64, rows, atts, consumed: int, cursor: string) -> bool {
	c, ok := loaded(t, s, key)
	defer collection_destroy(&c)
	if !ok {return false}
	ok = testing.expect_value(t, c.gen, gen) && ok
	ok = testing.expect_value(t, len(c.rows), rows) && ok
	ok = testing.expect_value(t, len(c.attachments), atts) && ok
	ok = testing.expect_value(t, len(c.cursors), consumed) && ok
	ok = testing.expect_value(t, c.cursor, cursor) && ok
	return ok
}

// One page staged in memory against the durable head and not yet written.
@(private)
Staged :: struct {
	coll:   Collection,
	page:   Page,
	before: u64,
}

// Stages one page against the durable head, after the fault of each call. False,
// after one report: there is no head, no cursor or no transition, nothing is
// held and nothing may be written.
@(private)
calls_stage :: proc(c: ^Calls, s: ^Store, key: string, rows: []Item, next: string, atts: []Attachment, loc := #caller_location) -> (Staged, bool) {
	coll, found, st := calls_load(c, s, key)
	if !loaded_head(found, st, c.data, c.report, loc) {
		collection_destroy(&coll)
		return {}, false
	}
	// The page borrows its cursor, so it must not point into coll.
	c.copies += 1
	copier := context.temp_allocator
	refused := Flaky{backing = context.temp_allocator, fail_at = 1}
	if c.fault == .Cursor_Refused && c.copies == c.at {copier = flaky_allocator(&refused)}
	cursor, cerr := strings.clone(coll.cursor, copier)
	if !needed(cerr == nil, "there is no copy of the cursor", c.data, c.report, loc) {
		collection_destroy(&coll)
		return {}, false
	}
	pg := Page{gen = coll.gen, cursor = cursor, items = rows, next = next, attachments = atts}
	if c.fault == .Transition_Refused && c.copies == c.at {pg.gen += 1}
	before := coll.gen
	if !needed(page_commit(&coll, pg, .Granted, false) == .Ok, "the page is not admitted", c.data, c.report, loc) {
		collection_destroy(&coll)
		return {}, false
	}
	return Staged{coll, pg, before}, true
}

@(private)
stage :: proc(t: ^testing.T, s: ^Store, key: string, rows: []Item, next: string, atts: []Attachment) -> (Staged, bool) {
	clean := Calls{report = report_to_test, data = t}
	return calls_stage(&clean, s, key, rows, next, atts)
}

// Stages one page and writes it. Without staged nothing was offered to the store
// and the status says nothing.
@(private)
calls_stage_commit :: proc(c: ^Calls, s: ^Store, key: string, rows: []Item, next: string, atts: []Attachment) -> (st: Status, uncertain, staged: bool) {
	page, ok := calls_stage(c, s, key, rows, next, atts)
	if !ok {return .Storage, false, false}
	defer collection_destroy(&page.coll)
	c.commits += 1
	st, uncertain = store_commit_page(s, key, page.before, page.page, &page.coll)
	return st, uncertain, true
}

// commit_staged stages one page and writes it. uncertain is the store's own
// report that the commit may or may not be durable.
@(private)
commit_staged :: proc(t: ^testing.T, s: ^Store, key: string, rows: []Item, next: string, atts: []Attachment) -> (st: Status, uncertain, staged: bool) {
	clean := Calls{report = report_to_test, data = t}
	return calls_stage_commit(&clean, s, key, rows, next, atts)
}

// commit_staged with the expected status and a known outcome. On false the
// scenario stops: its writer may not be used again.
@(private)
stage_commit :: proc(t: ^testing.T, s: ^Store, key: string, rows: []Item, next: string, atts: []Attachment, want := Status.Ok, loc := #caller_location) -> bool {
	st, uncertain, staged := commit_staged(t, s, key, rows, next, atts)
	// A setup failure was reported and is never the expected refusal.
	if !staged {return false}
	testing.expect_value(t, st, want, loc = loc)
	testing.expect(t, !uncertain, "the outcome of the commit is unknown", loc = loc)
	return may_continue(st, uncertain, want)
}

// A missing head, a refused cursor copy or a refused transition is one report,
// and no page is written.
@(private)
check_refused_staging :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	if !stage_commit(t, &s, key, {item_of("A", "t1")}, "p2", nil) {return}
	rows := [?]Item{item_of("B", "t1")}
	for fault in ([]Fault{.Head_Missing, .Head_Failed, .Cursor_Refused, .Transition_Refused}) {
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = fault, at = 1}
		_, _, staged := calls_stage_commit(&calls, &s, key, rows[:], "p3", nil)
		testing.expectf(t, !staged && reports == 1 && calls.commits == 0, "%v: %d reports, %d commits", fault, reports, calls.commits)
		expect_state(t, &s, key, 1, 1, 0, 0, "p2")
	}
	calls := Calls{report = report_to_test, data = t}
	wrote, uncertain, staged := calls_stage_commit(&calls, &s, key, rows[:], "p3", nil)
	testing.expect(t, staged && calls.commits == 1)
	if !committed(t, wrote, uncertain, .Ok) {return}
	expect_state(t, &s, key, 2, 2, 0, 1, "p3")
}
