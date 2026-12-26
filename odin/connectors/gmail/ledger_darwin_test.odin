#+test
#+build darwin
package gmail

// Durable behaviour over the pinned Hako SQLite archive. Every test opens real
// database files under the private TMPDIR of the run, reopens them with fresh
// handles and reads back what survived. Failures are injected with triggers and
// a deferred foreign key inside the same SQLite, so the store code under test
// is the production code and nothing is replaced.

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

// The key of the collection "x". The caller stops on false.
@(private)
test_key :: proc(t: ^testing.T, loc := #caller_location) -> (string, bool) {
	_, key, ok := scenario(t, "collect", "x", loc = loc)
	return key, ok
}

@(private)
db_path :: proc(root: string) -> string {
	return fmt.tprintf("%s/gmail.db", root)
}

@(private)
expect_usage :: proc(t: ^testing.T, s: ^Store, key: string, requests, bytes, refs, pend_requests, pend_bytes: u64) {
	u, st := usage_read(s, key)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, u.requests, requests)
	testing.expect_value(t, u.bytes, bytes)
	testing.expect_value(t, u.refs, refs)
	testing.expect_value(t, u.pend_requests, pend_requests)
	testing.expect_value(t, u.pend_bytes, pend_bytes)
}

// A page whose ids and keys arrive in reverse, all of them before the committed
// ones, reloads in the order of storage and matches what was merged in memory.
@(private = "file")
reversed_page_reloads :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	prefix := [?]Attachment{att_of("y", "k1", "1"), att_of("z", "k1", "1")}
	if !stage_commit(t, &s, key, {item_of("y", "t1"), item_of("z", "t1")}, "p2", prefix[:]) {return}
	added := [?]Attachment{att_of("b", "k2", "2"), att_of("b", "k1", "1"), att_of("a", "k2", "2"), att_of("a", "k1", "1")}
	rows := [?]Item{item_of("b", "t1"), item_of("a", "t1")}
	staged, ok := stage(t, &s, key, rows[:], "", added[:])
	if !ok {return}
	defer collection_destroy(&staged.coll)
	wrote, uncertain := store_commit_page(&s, key, staged.before, staged.page, &staged.coll)
	testing.expect_value(t, wrote, Status.Ok)
	testing.expect(t, !uncertain)
	if !may_continue(wrote, uncertain, .Ok) {return}
	testing.expect_value(t, added[0].message, "b")
	d, dok := loaded(t, &s, key)
	defer collection_destroy(&d)
	if !dok {return}
	testing.expect(t, same_collection(&staged.coll, &d))
	same_digests(&d, &staged.coll, context.temp_allocator, context.temp_allocator, t, report_to_test)
	if !testing.expect_value(t, len(d.attachments), 6) {return}
	order := [?][2]string{{"a", "k1"}, {"a", "k2"}, {"b", "k1"}, {"b", "k2"}, {"y", "k1"}, {"z", "k1"}}
	for want, i in order {
		testing.expect(t, d.attachments[i].message == want[0] && d.attachments[i].key == want[1])
	}
	// The head that was written is the one a reconciliation looks for.
	outcome, unchanged := reconcile_head(&s, key, staged.before, &staged.coll)
	testing.expect_value(t, outcome, Status.Ok)
	testing.expect(t, !unchanged)
}

// Two pages, a reload on a fresh read only handle and rows that do not parse.
// Every step that a later one needs is judged, and stops the scenario.
@(private = "file")
restart_reloads :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	want := ""
	{
		s, st := calls_open(calls, path, true)
		if !needed(st == .Ok, "the store does not open", calls.data, calls.report) {return}
		defer store_close(&s)
		if !needed(store_create(&s, key) == .Ok, "there is no new head", calls.data, calls.report) {return}
		first := [?]Attachment{att_of("A", "att1", "1"), att_of("B", "p.1", "1")}
		if !stage_commit(t, &s, key, {item_of("A", "t1"), item_of("B", "t1")}, "p2", first[:]) {return}
		// Page two repeats A with other attachments and adds C. Only C keeps its own.
		changed := att_of("A", "att1", "1")
		changed.summary = "changed"
		second := [?]Attachment{changed, att_of("A", "att2", "2"), att_of("C", "att1", "1")}
		if !stage_commit(t, &s, key, {item_of("A", "t1"), item_of("C", "t2")}, "", second[:]) {return}
		c, found, lst := calls_load(calls, &s, key)
		defer collection_destroy(&c)
		if !loaded_head(found, lst, calls.data, calls.report) {return}
		rendered_it: bool
		want, rendered_it = kept_digest(&c, context.temp_allocator, calls.data, calls.report)
		if !rendered_it {return}
	}
	// A read only handle opened later sees exactly the committed prefix.
	r, rst := calls_open(calls, path, false)
	if !needed(rst == .Ok, "the store does not reopen", calls.data, calls.report) {return}
	defer store_close(&r)
	d, dfound, dst := calls_load(calls, &r, key)
	defer collection_destroy(&d)
	if !loaded_head(dfound, dst, calls.data, calls.report) {return}
	if !needed(len(d.rows) == 3 && len(d.attachments) == 3, "the head holds other counts", calls.data, calls.report) {return}
	at, found := find_attachment(&d, "A", "att1")
	if !needed(found, "the head lost an attachment", calls.data, calls.report) {return}
	got, rendered_it := kept_digest(&d, context.temp_allocator, calls.data, calls.report)
	if !rendered_it {return}
	testing.expect_value(t, got, want)
	testing.expect_value(t, d.gen, u64(2))
	testing.expect(t, d.done)
	testing.expect_value(t, d.attachments[at].summary, "abc")
	testing.expect_value(t, d.attachments[at].status, Part_Status.Extracted)
	_, extra := find_attachment(&d, "A", "att2")
	testing.expect(t, !extra)
	testing.expect(t, strings.contains(want, `"attachments":[`))

	// A stored row that does not parse is a storage failure, never a skipped row.
	w, wst := store_open(path, true)
	if !testing.expect_value(t, wst, Status.Ok) {return}
	defer store_close(&w)
	corrupt := [?]string {
		"UPDATE attachments SET status='bogus' WHERE message='A'",
		"UPDATE attachments SET status='extracted' WHERE message='A'; UPDATE attachments SET size=-1 WHERE message='A'",
		"UPDATE attachments SET size=2147483648 WHERE message='A'",
		// SQLite would read these as 3 and 2.
		"UPDATE attachments SET size='3x' WHERE message='A'",
		"UPDATE attachments SET size=2.5 WHERE message='A'",
		// The same after a row that is sound.
		"UPDATE attachments SET size=3 WHERE message='A'; UPDATE attachments SET size='3x' WHERE message='B'",
		"UPDATE attachments SET size=2.5 WHERE message='B'",
	}
	for sql in corrupt {
		testing.expectf(t, exec(&w, sql), "setup %s", sql)
		broken, loaded_back, lst := store_load(&w, key, context.allocator)
		testing.expectf(t, !loaded_back && lst == .Storage, "%s gave %v", sql, lst)
		collection_destroy(&broken)
	}
	// Both ends of the range are read.
	if !testing.expect(t, exec(&w, "UPDATE attachments SET size=0 WHERE message='A'; UPDATE attachments SET size=2147483647 WHERE message='B'")) {return}
	ends, eok := loaded(t, &w, key)
	defer collection_destroy(&ends)
	if !eok || !testing.expect_value(t, len(ends.attachments), 3) {return}
	testing.expect_value(t, ends.attachments[0].size, 0)
	testing.expect_value(t, ends.attachments[1].size, MAX_COUNT)
}

// The restart as it is, and then with one fault at each step that the next one
// depends on.
@(private = "file")
check_restart :: proc(t: ^testing.T) {
	clean := Calls{report = report_to_test, data = t}
	restart_reloads(t, &clean)
	testing.expect(t, clean.opens == 2 && clean.loads == 2, "another number of store calls")
	Row :: struct {
		fault:            Fault,
		at, opens, loads: int,
	}
	rows := [?]Row {
		{.Open_Failed, 1, 1, 0},
		{.Head_Missing, 1, 1, 1},
		{.Open_Failed, 2, 2, 1},
		{.Head_Missing, 2, 2, 2},
		{.Head_Failed, 2, 2, 2},
		{.Parts_Dropped, 2, 2, 2},
		{.Parts_Renamed, 2, 2, 2},
	}
	for row in rows {
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = row.fault, at = row.at}
		restart_reloads(t, &calls)
		testing.expectf(t, reports == 1 && calls.opens == row.opens && calls.loads == row.loads,
			"%v at %d: %d reports, %d opens, %d loads", row.fault, row.at, reports, calls.opens, calls.loads)
	}
}

@(test)
store_persists_attachments_and_reloads_the_same_digest_after_reopen :: proc(t: ^testing.T) {
	reversed_page_reloads(t)
	check_restart(t)
}

// Each refused statement rolls the whole page back.
@(private = "file")
rollback_scenario :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	atts := [?]Attachment{att_of("A", "att1", "1")}
	// A page offered to the store. On false the scenario stops.
	offer :: proc(t: ^testing.T, c: ^Calls, s: ^Store, key: string, rows: []Item, next: string, atts: []Attachment, want := Status.Ok) -> bool {
		c.commits += 1
		return stage_commit(t, s, key, rows, next, atts, want)
	}

	// The second row fails after the head and the first row were written.
	if !calls_statement(calls, &s, "CREATE TRIGGER fail_row BEFORE INSERT ON rows WHEN NEW.id='bad' BEGIN SELECT RAISE(ABORT,'injected'); END") {return}
	if !offer(t, calls, &s, key, {item_of("A", "t1"), item_of("bad", "t1")}, "p2", atts[:], .Storage) {return}
	expect_state(t, &s, key, 0, 0, 0, 0, "")
	if !calls_statement(calls, &s, "DROP TRIGGER fail_row") {return}

	// An attachment fails after its row was written.
	if !calls_statement(calls, &s, "CREATE TRIGGER fail_att BEFORE INSERT ON attachments WHEN NEW.att='boom' BEGIN SELECT RAISE(ABORT,'injected'); END") {return}
	boom := [?]Attachment{att_of("A", "boom", "1")}
	if !offer(t, calls, &s, key, {item_of("A", "t1")}, "p2", boom[:], .Storage) {return}
	expect_state(t, &s, key, 0, 0, 0, 0, "")
	if !calls_statement(calls, &s, "DROP TRIGGER fail_att") {return}

	// A good page lands, then later failures leave it exactly as it was.
	if !offer(t, calls, &s, key, {item_of("A", "t1")}, "p2", atts[:]) {return}
	expect_state(t, &s, key, 1, 1, 1, 0, "p2")
	next_atts := [?]Attachment{att_of("B", "att1", "1")}
	if !calls_statement(calls, &s, "CREATE TRIGGER fail_cursor BEFORE INSERT ON cursors BEGIN SELECT RAISE(ABORT,'injected'); END") {return}
	if !offer(t, calls, &s, key, {item_of("B", "t1")}, "p3", next_atts[:], .Storage) {return}
	expect_state(t, &s, key, 1, 1, 1, 0, "p2")
	if !calls_statement(calls, &s, "DROP TRIGGER fail_cursor") {return}
	if !calls_statement(calls, &s, "CREATE TRIGGER fail_head BEFORE UPDATE ON heads BEGIN SELECT RAISE(ABORT,'injected'); END") {return}
	if !offer(t, calls, &s, key, {item_of("B", "t1")}, "p3", next_atts[:], .Storage) {return}
	expect_state(t, &s, key, 1, 1, 1, 0, "p2")
	if !calls_statement(calls, &s, "DROP TRIGGER fail_head") {return}

	// Nothing of the failed pages lingers. The same page now commits once.
	if !offer(t, calls, &s, key, {item_of("B", "t1")}, "p3", next_atts[:]) {return}
	expect_state(t, &s, key, 2, 2, 2, 1, "p3")
}

@(test)
injected_write_failure_before_commit_rolls_back_rows_attachments_and_cursors :: proc(t: ^testing.T) {
	clean := Calls{report = report_to_test, data = t}
	rollback_scenario(t, &clean)
	testing.expect(t, clean.statements == 8 && clean.commits == 6, "another number of steps")
	// Statement at is refused after commits pages were offered.
	Row :: struct {
		at, commits: int,
	}
	for row in ([]Row{{1, 0}, {2, 1}, {3, 1}, {4, 2}, {5, 3}, {6, 4}, {7, 4}, {8, 5}}) {
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = .Statement_Refused, at = row.at}
		rollback_scenario(t, &calls)
		testing.expectf(t, reports == 1 && calls.statements == row.at && calls.commits == row.commits,
			"statement %d: %d reports, %d statements, %d pages", row.at, reports, calls.statements, calls.commits)
	}
}

// The contention itself: the page is offered only while the other writer holds
// the database, and again only after it has let go.
@(private = "file")
busy_writer :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	a, ast := calls_open(calls, db_path(root), true)
	if !needed(ast == .Ok, "the store does not open", calls.data, calls.report) {return}
	defer store_close(&a)
	// Closing also ends a lock that a refused ROLLBACK left.
	b, bst := calls_open(calls, db_path(root), true)
	if !needed(bst == .Ok, "the other writer does not open", calls.data, calls.report) {return}
	defer store_close(&b)
	if !needed(calls_create(calls, &a, key) == .Ok, "there is no new head", calls.data, calls.report) {return}
	// Another writer holds the database for longer than the busy timeout.
	if !calls_begin(calls, &b, "BEGIN IMMEDIATE") {return}
	// A refused BEGIN wrote nothing, so the outcome is known, not uncertain.
	calls.commits += 1
	if !stage_commit(t, &a, key, {item_of("A", "t1")}, "p2", nil, .Storage) {return}
	if !calls_rollback(calls, &b) {return}
	expect_state(t, &a, key, 0, 0, 0, 0, "")
	calls.commits += 1
	if !stage_commit(t, &a, key, {item_of("A", "t1")}, "p2", nil) {return}
	expect_state(t, &b, key, 1, 1, 0, 0, "p2")
}

@(test)
busy_writer_is_refused_without_writing_and_the_page_commits_later :: proc(t: ^testing.T) {
	clean := Calls{report = report_to_test, data = t}
	busy_writer(t, &clean)
	testing.expect(t, clean.begins == 1 && clean.rollbacks == 1 && clean.commits == 2, "another number of steps")
	Row :: struct {
		fault:                 Fault,
		begins, rolls, offers: int,
	}
	for row in ([]Row{{.Begin_Refused, 1, 0, 0}, {.Rollback_Refused, 1, 1, 1}}) {
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = row.fault, at = 1}
		busy_writer(t, &calls)
		testing.expectf(t, reports == 1 && calls.begins == row.begins && calls.rollbacks == row.rolls && calls.commits == row.offers,
			"%v: %d reports, %d begins, %d rollbacks, %d pages", row.fault, reports, calls.begins, calls.rollbacks, calls.commits)
	}
}

// The ordinary setup commit that a run of the scenario blocks.
@(private = "file")
Block :: enum {
	None,
	Landed,
	Moved,
}

// Writes a staged page. The scenario may go on only on true.
@(private = "file")
setup_commit :: proc(t: ^testing.T, s: ^Store, key: string, staged: ^Staged, blocked: bool, loc := #caller_location) -> bool {
	wrote, uncertain := store_commit_page(s, key, staged.before, staged.page, &staged.coll)
	testing.expect_value(t, wrote, blocked ? Status.Storage : Status.Ok, loc = loc)
	testing.expect(t, !uncertain, "the outcome of the commit is unknown", loc = loc)
	return may_continue(wrote, uncertain, .Ok)
}

// Returns how many of the two setup commits landed. It stops after the first
// that does not, with the durable head checked on a fresh handle.
@(private = "file")
lost_commit :: proc(t: ^testing.T, block: Block) -> (landed_commits: int) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(path, true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	// Staged pages borrow these rows until the end of the scenario.
	rows_a := [?]Item{item_of("A", "t1")}
	rows_b := [?]Item{item_of("B", "t1")}
	rows_lost := [?]Item{item_of("lost", "t1")}
	if block != .None {
		sql := block == .Landed \
			? "CREATE TRIGGER block_setup BEFORE INSERT ON rows WHEN NEW.id='A' BEGIN SELECT RAISE(ABORT,'injected'); END" \
			: "CREATE TRIGGER block_setup BEFORE INSERT ON rows WHEN NEW.id='B' BEGIN SELECT RAISE(ABORT,'injected'); END"
		if !testing.expect(t, exec(&s, sql), "block") {return}
	}

	// The page landed and its reply was lost. A reopened handle proves it.
	landed, lok := stage(t, &s, key, rows_a[:], "p2", nil)
	if !lok {return}
	defer collection_destroy(&landed.coll)
	if !setup_commit(t, &s, key, &landed, block == .Landed) {
		r, rst := store_open(path, false)
		if !testing.expect_value(t, rst, Status.Ok) {return}
		defer store_close(&r)
		expect_state(t, &r, key, 0, 0, 0, 0, "")
		return
	}
	landed_commits = 1
	f1, f1st := store_open(path, true)
	if !testing.expect_value(t, f1st, Status.Ok) {return}
	defer store_close(&f1)
	testing.expect_value(t, store_reconcile(&f1, key, landed.before, &landed.coll), Status.Ok)
	// A head that holds another continuation than the page is not this page.
	// Read only copies that share the storage of landed.coll.
	other_next := landed.coll
	other_next.cursor = "zzz"
	testing.expect_value(t, store_reconcile(&f1, key, landed.before, &other_next), Status.Stale)
	ended := landed.coll
	ended.cursor, ended.done = "", true
	testing.expect_value(t, store_reconcile(&f1, key, landed.before, &ended), Status.Stale)

	// A page that never landed: the head did not move, so the read repeats.
	never, nok := stage(t, &s, key, rows_b[:], "p3", nil)
	if !nok {return}
	defer collection_destroy(&never.coll)
	testing.expect_value(t, store_reconcile(&f1, key, never.before, &never.coll), Status.Storage)
	expect_state(t, &f1, key, 1, 1, 0, 0, "p2")
	// The head moved past the page. Another writer got further.
	if !setup_commit(t, &s, key, &never, block == .Moved) {
		expect_state(t, &f1, key, 1, 1, 0, 0, "p2")
		return
	}
	landed_commits = 2
	testing.expect_value(t, store_reconcile(&f1, key, landed.before, &landed.coll), Status.Stale)
	// A page the head does not know at all.
	testing.expect_value(t, store_reconcile(&f1, "no-such-key", 0, &landed.coll), Status.Storage)
	expect_state(t, &f1, key, 2, 2, 0, 1, "p3")

	// A real failed COMMIT. A deferred foreign key is violated at the end of the
	// transaction, so every statement succeeds and only COMMIT fails. The store
	// must report the outcome as uncertain and leave the head where it was.
	for sql in ([]string {
		"PRAGMA foreign_keys=ON",
		"CREATE TABLE nowhere(id INTEGER PRIMARY KEY)",
		"CREATE TABLE pin(id INTEGER PRIMARY KEY REFERENCES nowhere(id) DEFERRABLE INITIALLY DEFERRED)",
		"CREATE TRIGGER lose_commit AFTER INSERT ON rows WHEN NEW.id='lost' BEGIN INSERT INTO pin(id) VALUES(1); END",
	}) {
		if !testing.expectf(t, exec(&s, sql), "setup %s", sql) {return}
	}
	doomed, dok := stage(t, &s, key, rows_lost[:], "p4", nil)
	if !dok {return}
	defer collection_destroy(&doomed.coll)
	wrote, uncertain := store_commit_page(&s, key, doomed.before, doomed.page, &doomed.coll)
	testing.expect_value(t, wrote, Status.Storage)
	testing.expect(t, uncertain)
	if wrote != .Storage || !uncertain {return}
	// The writer of an unknown outcome is retired.
	store_close(&s)
	f2, f2st := store_open(path, true)
	if !testing.expect_value(t, f2st, Status.Ok) {return}
	defer store_close(&f2)
	testing.expect_value(t, store_reconcile(&f2, key, doomed.before, &doomed.coll), Status.Storage)
	expect_state(t, &f2, key, 2, 2, 0, 1, "p3")

	// With the fault removed a fresh writer commits the same page once. Foreign
	// keys are off on a new connection.
	w, wst := store_open(path, true)
	if !testing.expect_value(t, wst, Status.Ok) {return}
	defer store_close(&w)
	if !testing.expect(t, exec(&w, "DROP TRIGGER lose_commit"), "drop") {return}
	retry, rok := stage(t, &w, key, rows_lost[:], "p4", nil)
	if !rok {return}
	defer collection_destroy(&retry.coll)
	if !setup_commit(t, &w, key, &retry, false) {return}
	testing.expect_value(t, store_reconcile(&f2, key, retry.before, &retry.coll), Status.Ok)
	expect_state(t, &f2, key, 3, 3, 0, 2, "p4")
	return
}

@(test)
lost_commit_is_reconciled_from_the_durable_head_on_a_fresh_handle :: proc(t: ^testing.T) {
	testing.expect_value(t, lost_commit(t, .Landed), 0)
	testing.expect_value(t, lost_commit(t, .Moved), 1)
	testing.expect_value(t, lost_commit(t, .None), 2)

	check_refused_staging(t)
	check_borrow_reconciliation(t)
	reconcile_refuses_the_page_of_another_writer(t)
	reconcile_refuses_a_competing_final_page(t)
}

@(test)
reservation_survives_a_crash_and_is_charged_in_full_on_recovery :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	first, fst := store_open(path, true)
	testing.expect_value(t, fst, Status.Ok)
	defer store_close(&first)
	testing.expect_value(t, store_create(&first, key), Status.Ok)
	l1: Ledger
	testing.expect_value(t, ledger_begin(&l1, &first, key, 0), Status.Ok)
	granted, rst := ledger_reserve(&l1, 5000)
	testing.expect_value(t, rst, Status.Ok)
	testing.expect_value(t, granted, 5000)
	// The reservation is durable before the request would leave.
	expect_usage(t, &first, key, 0, 0, 0, 1, 5000)
	opened, _ := usage_read(&first, key)

	// The run dies here with no settle. A new process opens the file and begins.
	second, sst := store_open(path, true)
	testing.expect_value(t, sst, Status.Ok)
	defer store_close(&second)
	l2: Ledger
	testing.expect_value(t, ledger_begin(&l2, &second, key, 0), Status.Ok)
	// The unsettled request is charged in full and the epoch moves on.
	expect_usage(t, &second, key, 1, 5000, 0, 0, 0)
	recovered, _ := usage_read(&second, key)
	testing.expect_value(t, recovered.epoch, opened.epoch + 1)
	// A late reply of the dead run cannot charge a second time or dispatch more.
	testing.expect_value(t, ledger_settle(&l1, 10, false), Status.Stale)
	expect_usage(t, &second, key, 1, 5000, 0, 0, 0)
	_, late := ledger_reserve(&l1, 10)
	testing.expect_value(t, late, Status.Stale)
	expect_usage(t, &second, key, 1, 5000, 0, 0, 0)
	// The recovered run carries on from the recorded use.
	g2, r2 := ledger_reserve(&l2, 100)
	testing.expect_value(t, r2, Status.Ok)
	testing.expect_value(t, g2, 100)
	testing.expect_value(t, ledger_settle(&l2, 40, false), Status.Ok)
	expect_usage(t, &second, key, 2, 5040, 0, 0, 0)
	// A third handle, read only and opened later, sees the same totals.
	third, tst := store_open(path, false)
	testing.expect_value(t, tst, Status.Ok)
	defer store_close(&third)
	expect_usage(t, &third, key, 2, 5040, 0, 0, 0)

	failed_begin_publishes_nothing(t)
}

@(test)
durable_ceilings_hold_for_requests_bytes_references_and_corrupt_rows :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	l: Ledger
	testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok)

	// Requests. The last allowed one goes out and the next is a limit failure.
	testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET requests=%d", MAX_REQUESTS - 1)))
	granted, rst := ledger_reserve(&l, 10)
	testing.expect_value(t, rst, Status.Ok)
	testing.expect_value(t, granted, 10)
	testing.expect_value(t, ledger_settle(&l, 10, false), Status.Ok)
	expect_usage(t, &s, key, MAX_REQUESTS, 10, 0, 0, 0)
	_, rst = ledger_reserve(&l, 10)
	testing.expect_value(t, rst, Status.Limit)
	expect_usage(t, &s, key, MAX_REQUESTS, 10, 0, 0, 0)

	// Bytes. A read that needs its whole envelope is refused when less remains.
	testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET requests=0,bytes=%d", MAX_RESPONSE_TOTAL - 10)))
	_, rst = ledger_reserve(&l, 100, true)
	testing.expect_value(t, rst, Status.Limit)
	expect_usage(t, &s, key, 0, MAX_RESPONSE_TOTAL - 10, 0, 0, 0)
	// A shorter read gets only what remains and then the budget is spent.
	granted, rst = ledger_reserve(&l, 100)
	testing.expect_value(t, rst, Status.Ok)
	testing.expect_value(t, granted, 10)
	expect_usage(t, &s, key, 0, MAX_RESPONSE_TOTAL - 10, 0, 1, 10)
	testing.expect_value(t, ledger_settle(&l, 10, false), Status.Ok)
	expect_usage(t, &s, key, 1, MAX_RESPONSE_TOTAL, 0, 0, 0)
	_, rst = ledger_reserve(&l, 1)
	testing.expect_value(t, rst, Status.Limit)
	expect_usage(t, &s, key, 1, MAX_RESPONSE_TOTAL, 0, 0, 0)

	// References. Exactly the ceiling is fine. One more is kept and refused.
	testing.expect(t, exec(&s, "UPDATE budgets SET requests=0,bytes=0,refs=0"))
	testing.expect_value(t, ledger_refs(&l, MAX_REFS), Status.Ok)
	testing.expect_value(t, ledger_refs(&l, 0), Status.Ok)
	testing.expect_value(t, ledger_refs(&l, -5), Status.Ok)
	expect_usage(t, &s, key, 0, 0, MAX_REFS, 0, 0)
	testing.expect_value(t, ledger_refs(&l, 1), Status.Limit)
	expect_usage(t, &s, key, 0, 0, MAX_REFS + 1, 0, 0)
	_, rst = ledger_reserve(&l, 10)
	testing.expect_value(t, rst, Status.Limit)

	// A corrupt row stops every later step instead of resetting a limit.
	testing.expect(t, exec(&s, "UPDATE budgets SET refs=0,bytes=-1"))
	other: Ledger
	testing.expect_value(t, ledger_begin(&other, &s, key, 0), Status.Storage)
	_, rst = ledger_reserve(&l, 10)
	testing.expect_value(t, rst, Status.Storage)
	testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET bytes=0,requests=%d", MAX_REQUESTS + 1)))
	testing.expect_value(t, ledger_begin(&other, &s, key, 0), Status.Storage)
	testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET requests=0,bytes=%d", MAX_RESPONSE_TOTAL + 1)))
	testing.expect_value(t, ledger_begin(&other, &s, key, 0), Status.Storage)
	testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET bytes=0,refs=%d", MAX_REFS * 2 + 1)))
	testing.expect_value(t, ledger_begin(&other, &s, key, 0), Status.Storage)

	check_corrupt_reservations(t)
	check_last_recovery(t)
}

@(test)
reservation_refuses_other_holders_a_moved_head_and_a_finished_collection :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s1, st1 := store_open(path, true)
	testing.expect_value(t, st1, Status.Ok)
	defer store_close(&s1)
	s2, st2 := store_open(path, true)
	testing.expect_value(t, st2, Status.Ok)
	defer store_close(&s2)
	testing.expect_value(t, store_create(&s1, key), Status.Ok)
	l1, l2: Ledger
	testing.expect_value(t, ledger_begin(&l1, &s1, key, 0), Status.Ok)
	testing.expect_value(t, ledger_begin(&l2, &s2, key, 0), Status.Ok)

	// Another live holder with an open reservation blocks the dispatch.
	_, rst := ledger_reserve(&l2, 50)
	testing.expect_value(t, rst, Status.Ok)
	_, rst = ledger_reserve(&l1, 50)
	testing.expect_value(t, rst, Status.Stale)
	expect_usage(t, &s1, key, 0, 0, 0, 1, 50)
	testing.expect_value(t, ledger_settle(&l2, 50, false), Status.Ok)
	expect_usage(t, &s1, key, 1, 50, 0, 0, 0)
	// After the other holder settled this one may go.
	_, rst = ledger_reserve(&l1, 50)
	testing.expect_value(t, rst, Status.Ok)
	// One open reservation per holder.
	_, rst = ledger_reserve(&l1, 50)
	testing.expect_value(t, rst, Status.Storage)
	testing.expect_value(t, ledger_settle(&l1, 0, false), Status.Ok)
	testing.expect_value(t, ledger_settle(&l1, 0, false), Status.Storage)
	expect_usage(t, &s1, key, 2, 50, 0, 0, 0)
	_, rst = ledger_reserve(&l1, 0)
	testing.expect_value(t, rst, Status.Storage)

	// The head moves with a committed page. The old generation may not dispatch.
	c, cok := loaded(t, &s1, key)
	defer collection_destroy(&c)
	if !cok {return}
	if !published(t, &s1, key, &c, {"A"}, "p2") {return}
	_, rst = ledger_reserve(&l1, 10)
	testing.expect_value(t, rst, Status.Stale)
	expect_usage(t, &s1, key, 2, 50, 0, 0, 0)
	l1.gen = c.gen
	_, rst = ledger_reserve(&l1, 10)
	testing.expect_value(t, rst, Status.Ok)
	testing.expect_value(t, ledger_settle(&l1, 10, false), Status.Ok)

	// A finished collection dispatches nothing more.
	if !published(t, &s1, key, &c, {"B"}, "") {return}
	l1.gen = c.gen
	_, rst = ledger_reserve(&l1, 10)
	testing.expect_value(t, rst, Status.Complete)
	expect_usage(t, &s1, key, 3, 60, 0, 0, 0)
}

@(test)
settle_charges_received_bytes_or_the_whole_reservation_and_survives_reopen :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	l: Ledger
	testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok)

	// A reply charges the bytes it carried, not what was reserved.
	_, rst := ledger_reserve(&l, 800)
	testing.expect_value(t, rst, Status.Ok)
	testing.expect_value(t, ledger_settle(&l, 300, false), Status.Ok)
	expect_usage(t, &s, key, 1, 300, 0, 0, 0)
	// A failed read charges the whole reservation. The provider may have sent it.
	_, rst = ledger_reserve(&l, 700)
	testing.expect_value(t, rst, Status.Ok)
	testing.expect_value(t, ledger_settle(&l, 0, true), Status.Ok)
	expect_usage(t, &s, key, 2, 1000, 0, 0, 0)
	// A negative count charges nothing but still counts the request.
	_, rst = ledger_reserve(&l, 50)
	testing.expect_value(t, rst, Status.Ok)
	testing.expect_value(t, ledger_settle(&l, -5, false), Status.Ok)
	expect_usage(t, &s, key, 3, 1000, 0, 0, 0)
	// Charges stop at the ceiling and never pass it.
	testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET bytes=%d", MAX_RESPONSE_TOTAL - 5)))
	granted, rst2 := ledger_reserve(&l, 100)
	testing.expect_value(t, rst2, Status.Ok)
	testing.expect_value(t, granted, 5)
	testing.expect_value(t, ledger_settle(&l, 50, false), Status.Ok)
	expect_usage(t, &s, key, 4, MAX_RESPONSE_TOTAL, 0, 0, 0)

	// A ledger that was never begun passes every call through and writes nothing.
	idle: Ledger
	through, idle_rst := ledger_reserve(&idle, 77)
	testing.expect_value(t, idle_rst, Status.Ok)
	testing.expect_value(t, through, 77)
	testing.expect_value(t, ledger_settle(&idle, 1, false), Status.Ok)
	testing.expect_value(t, ledger_refs(&idle, 5), Status.Ok)
	expect_usage(t, &s, key, 4, MAX_RESPONSE_TOTAL, 0, 0, 0)

	// The totals are what a later process reads.
	r, rst3 := store_open(path, false)
	testing.expect_value(t, rst3, Status.Ok)
	defer store_close(&r)
	expect_usage(t, &r, key, 4, MAX_RESPONSE_TOTAL, 0, 0, 0)

	reused_host_stays_empty_without_a_provider(t)
	when FIXTURE {
		the_provider_stops_from_every_state(t)
		reused_host_stays_empty_with_a_provider(t)
		no_staged_item_is_lost_without_memory(t)
	}
}

// Ownership scenarios. They run inside the tests above, so the declared test
// counts of the gate stay exact.

// A ledger left over from an earlier use. No field may survive a failed begin.
@(private = "file")
STALE_MARK :: 9

// No connection holds a lock on the database of path. False after one report:
// it did not open, or the exclusive lock was not taken and given back.
@(private)
expect_unlocked :: proc(calls: ^Calls, path: string, loc := #caller_location) -> bool {
	s, st := calls_open(calls, path, true)
	if !needed(st == .Ok, "the store does not open", calls.data, calls.report, loc) {return false}
	defer store_close(&s)
	return calls_begin(calls, &s, "BEGIN EXCLUSIVE", loc) && calls_rollback(calls, &s, loc)
}

@(private = "file")
expect_refused_begin :: proc(t: ^testing.T, s: ^Store, key: string) {
	l := Ledger{store = s, key = "old", gen = STALE_MARK, epoch = STALE_MARK, held = STALE_MARK, open = true, active = true}
	testing.expect_value(t, ledger_begin(&l, s, key, 0), Status.Storage)
	testing.expect_value(t, l, Ledger{})
	// Inactive calls pass through and write nothing.
	granted, st := ledger_reserve(&l, STALE_MARK)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, granted, STALE_MARK)
	testing.expect_value(t, ledger_settle(&l, STALE_MARK, false), Status.Ok)
	testing.expect_value(t, ledger_refs(&l, STALE_MARK), Status.Ok)
}

@(private = "file")
failed_begin_publishes_nothing :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)

	// A nested BEGIN fails and the outer transaction stays open.
	testing.expect(t, exec(&s, "BEGIN IMMEDIATE"))
	expect_refused_begin(t, &s, key)
	testing.expect(t, exec(&s, "ROLLBACK"), "the outer transaction was ended")

	testing.expect(t, exec(&s, "CREATE TRIGGER fail_insert BEFORE INSERT ON budgets BEGIN SELECT RAISE(ABORT,'injected'); END"))
	expect_refused_begin(t, &s, key)
	if !no_budget(&s, key, t, report_to_test) {return}
	testing.expect(t, exec(&s, "DROP TRIGGER fail_insert"))

	// Leave one open reservation of 500 bytes for recovery to charge.
	holder: Ledger
	testing.expect_value(t, ledger_begin(&holder, &s, key, 0), Status.Ok)
	_, rst := ledger_reserve(&holder, 500)
	testing.expect_value(t, rst, Status.Ok)
	before, _ := usage_read(&s, key)

	testing.expect(t, exec(&s, "CREATE TRIGGER fail_recover BEFORE UPDATE ON budgets BEGIN SELECT RAISE(ABORT,'injected'); END"))
	expect_refused_begin(t, &s, key)
	expect_usage(t, &s, key, 0, 0, 0, 1, 500)
	testing.expect(t, exec(&s, "DROP TRIGGER fail_recover"))

	// A negative count is a corrupt row. Recovery before the check rolls back.
	testing.expect(t, exec(&s, "UPDATE budgets SET refs=-1"))
	expect_refused_begin(t, &s, key)
	testing.expect(t, exec(&s, "UPDATE budgets SET refs=0"))
	expect_usage(t, &s, key, 0, 0, 0, 1, 500)

	// Every statement succeeds and only COMMIT fails on the deferred key.
	testing.expect(t, exec(&s, "PRAGMA foreign_keys=ON"))
	testing.expect(t, exec(&s, "CREATE TABLE nowhere(id INTEGER PRIMARY KEY)"))
	testing.expect(t, exec(&s, "CREATE TABLE pin(id INTEGER PRIMARY KEY REFERENCES nowhere(id) DEFERRABLE INITIALLY DEFERRED)"))
	testing.expect(t, exec(&s, "CREATE TRIGGER fail_commit AFTER UPDATE ON budgets BEGIN INSERT INTO pin(id) VALUES(1); END"))
	testing.expect(t, exec(&s, "BEGIN IMMEDIATE"))
	testing.expect(t, exec(&s, "UPDATE budgets SET refs=refs"))
	testing.expect(t, !exec(&s, "COMMIT"), "the control commit must fail")
	testing.expect(t, exec(&s, "ROLLBACK"))
	expect_refused_begin(t, &s, key)
	clean := Calls{report = report_to_test, data = t}
	if !expect_unlocked(&clean, path) {return}
	expect_usage(t, &s, key, 0, 0, 0, 1, 500)
	after, _ := usage_read(&s, key)
	testing.expect_value(t, after.epoch, before.epoch)
	testing.expect(t, exec(&s, "DROP TRIGGER fail_commit"))

	// The same handle now recovers once and publishes every field.
	l: Ledger
	testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok)
	testing.expect_value(t, l, Ledger{store = &s, key = key, epoch = before.epoch + 1, active = true})
	expect_usage(t, &s, key, 1, 500, 0, 0, 0)
}

// A clock that is past every deadline of these tests.
@(private = "file")
long_past :: proc(env: ^Env) -> time.Duration {
	return time.Hour
}

@(private = "file")
counted_reconcile :: proc(calls: ^Calls, env: ^Env, store: ^Store, ledger: ^Ledger, key: string, before: u64, after: ^Collection, deadline: time.Duration = 0) -> Status {
	calls.reconciles += 1
	return reconcile_commit(env, store, ledger, key, before, after, deadline)
}

// reconcile_commit detaches the borrow and returns it only for a proven page.
@(private = "file")
reconcile_returns_the_borrow_only_when_proven :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	env := Env{store_root = root}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	l: Ledger
	if !testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok) {return}
	rows := [?]Item{item_of("A", "t1")}
	staged, ok := calls_stage(calls, &s, key, rows[:], "p2", nil)
	if !ok {return}
	defer collection_destroy(&staged.coll)
	published := l

	// The page never landed.
	testing.expect_value(t, counted_reconcile(calls, &env, &s, &l, key, staged.before, &staged.coll), Status.Storage)
	testing.expect_value(t, l, Ledger{})
	// Past the deadline it is the late commit. A head that is not there proves
	// nothing, and stays a storage failure.
	env.clock = long_past
	l = published
	testing.expect_value(t, counted_reconcile(calls, &env, &s, &l, key, staged.before, &staged.coll, time.Second), Status.Timeout)
	testing.expect_value(t, l, Ledger{})
	l = published
	testing.expect_value(t, counted_reconcile(calls, &env, &s, &l, "no-such-key", 0, &staged.coll, time.Second), Status.Storage)
	testing.expect_value(t, l, Ledger{})
	env.clock = nil
	l = published
	wrote, uncertain := store_commit_page(&s, key, staged.before, staged.page, &staged.coll)
	if !calls_committed(calls, wrote, uncertain, .Ok) {return}
	// The page landed. The borrow returns unchanged, with no second recovery.
	testing.expect_value(t, counted_reconcile(calls, &env, &s, &l, key, staged.before, &staged.coll), Status.Ok)
	testing.expect_value(t, l, published)
	// Another continuation is not this page.
	other := staged.coll
	other.cursor = "zzz"
	testing.expect_value(t, counted_reconcile(calls, &env, &s, &l, key, staged.before, &other), Status.Stale)
	testing.expect_value(t, l, Ledger{})
	// A deadline that has passed changes neither a proven nor a competing result.
	env.clock = long_past
	l = published
	testing.expect_value(t, counted_reconcile(calls, &env, &s, &l, key, staged.before, &staged.coll, time.Second), Status.Ok)
	testing.expect_value(t, l, published)
	testing.expect_value(t, counted_reconcile(calls, &env, &s, &l, key, staged.before, &other, time.Second), Status.Stale)
	testing.expect_value(t, l, Ledger{})
	env.clock = nil
	// The reopen fails under a missing directory.
	l = published
	env.store_root = fmt.tprintf("%s/missing", root)
	testing.expect_value(t, counted_reconcile(calls, &env, &s, &l, key, staged.before, &staged.coll), Status.Storage)
	testing.expect_value(t, l, Ledger{})
}

// The scenario as it is, and then with the outcome of its page unknown: one
// report, no reconciliation after it and no borrow to recover.
@(private = "file")
check_borrow_reconciliation :: proc(t: ^testing.T) {
	clean := Calls{report = report_to_test, data = t}
	reconcile_returns_the_borrow_only_when_proven(t, &clean)
	testing.expect(t, clean.commits == 1 && clean.reconciles == 8, "another number of store calls")
	reports := 0
	doubted := Calls{report = count_report, data = &reports, fault = .Commit_Doubted, at = 1}
	reconcile_returns_the_borrow_only_when_proven(t, &doubted)
	// Three reconciliations come before the page is written.
	testing.expectf(t, reports == 1 && doubted.commits == 1 && doubted.reconciles == 3,
		"%d reports, %d commits, %d reconciliations", reports, doubted.commits, doubted.reconciles)
}

// The next page that holds the id "lost" passes every statement and fails at
// COMMIT on this handle only, which is the one with foreign keys on.
@(private = "file")
lose_commit_of_lost :: proc(t: ^testing.T, s: ^Store) -> bool {
	for sql in ([]string {
		"PRAGMA foreign_keys=ON",
		"CREATE TABLE nowhere(id INTEGER PRIMARY KEY)",
		"CREATE TABLE pin(id INTEGER PRIMARY KEY REFERENCES nowhere(id) DEFERRABLE INITIALLY DEFERRED)",
		"CREATE TRIGGER lose_commit AFTER INSERT ON rows WHEN NEW.id='lost' BEGIN INSERT INTO pin(id) VALUES(1); END",
	}) {
		if !testing.expectf(t, exec(s, sql), "setup %s", sql) {return false}
	}
	return true
}

// Our final page is lost and another writer finishes the collection with other
// rows: same generation, empty continuation and done. Nothing of ours may be
// counted, and a resume reports what the winner stored.
@(private = "file")
reconcile_refuses_a_competing_final_page :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(path, true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	if !lose_commit_of_lost(t, &s) {return}
	l: Ledger
	if !testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok) {return}
	ours := [?]Item{item_of("lost", "t1")}
	doomed, dok := stage(t, &s, key, ours[:], "", nil)
	if !dok {return}
	defer collection_destroy(&doomed.coll)
	wrote, uncertain := store_commit_page(&s, key, doomed.before, doomed.page, &doomed.coll)
	testing.expect_value(t, wrote, Status.Storage)
	testing.expect(t, uncertain)

	w, wst := store_open(path, true)
	if !testing.expect_value(t, wst, Status.Ok) {return}
	defer store_close(&w)
	theirs := [?]Item{item_of("C", "t2"), item_of("D", "t2")}
	if !stage_commit(t, &w, key, theirs[:], "", nil) {return}
	c, cok := loaded(t, &w, key)
	defer collection_destroy(&c)
	if !cok {return}
	want, kept := kept_digest(&c, context.temp_allocator, t, report_to_test)
	if !kept {return}

	env := Env{store_root = root}
	testing.expect_value(t, reconcile_commit(&env, &s, &l, key, doomed.before, &doomed.coll), Status.Stale)
	testing.expect_value(t, l, Ledger{})
	d, ok := loaded(t, &s, key)
	defer collection_destroy(&d)
	if !ok {return}
	testing.expect_value(t, d.gen, doomed.before + 1)
	testing.expect(t, d.done)
	testing.expect_value(t, d.cursor, "")
	testing.expect_value(t, len(d.rows), 2)
	for id in ([]string{"C", "D"}) {
		_, found := find_row(&d, id)
		testing.expectf(t, found, "row %s", id)
	}
	_, lost := find_row(&d, "lost")
	testing.expect(t, !lost)
	got, rendered_it := kept_digest(&d, context.temp_allocator, t, report_to_test)
	if !rendered_it {return}
	testing.expect_value(t, got, want)

	// No port and no token: any provider request would fail the run.
	grants := host_grants()
	ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
	host := Env{ctx = &ctx, store_root = root}
	host_run(t, &host, "resume", "x", .Ok, `"pages":0,"messages":2,"complete":true`)
	testing.expect_value(t, host.requests, 0)
}

// Our COMMIT fails, then another writer commits a different page that ends at
// the same generation and continuation. It is not our page, whether it holds
// other rows or none, and a resume continues from what is durable.
@(private = "file")
reconcile_refuses_the_page_of_another_writer :: proc(t: ^testing.T) {
	ours := [?]Item{item_of("lost", "t1")}
	theirs := [?]Item{item_of("C", "t2")}
	for other_rows in ([]([]Item){theirs[:], nil}) {
		root := make_root(t)
		defer drop_root(root)
		path := db_path(root)
		key, keyed := test_key(t)
		if !keyed {return}
		s, st := store_open(path, true)
		if !testing.expect_value(t, st, Status.Ok) {return}
		defer store_close(&s)
		if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
		if !lose_commit_of_lost(t, &s) {return}
		l: Ledger
		if !testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok) {return}
		doomed, dok := stage(t, &s, key, ours[:], "p2", nil)
		if !dok {return}
		defer collection_destroy(&doomed.coll)
		wrote, uncertain := store_commit_page(&s, key, doomed.before, doomed.page, &doomed.coll)
		testing.expect_value(t, wrote, Status.Storage)
		testing.expect(t, uncertain)

		// The other writer has foreign keys off, so its commit lands.
		w, wst := store_open(path, true)
		if !testing.expect_value(t, wst, Status.Ok) {return}
		defer store_close(&w)
		if !stage_commit(t, &w, key, other_rows, "p2", nil) {return}
		c, cok := loaded(t, &w, key)
		defer collection_destroy(&c)
		if !cok {return}
		want, kept := kept_digest(&c, context.temp_allocator, t, report_to_test)
		if !kept {return}

		env := Env{store_root = root}
		testing.expect_value(t, reconcile_commit(&env, &s, &l, key, doomed.before, &doomed.coll), Status.Stale)
		testing.expect_value(t, l, Ledger{})
		d, ok := loaded(t, &s, key)
		defer collection_destroy(&d)
		if !ok {return}
		got, rendered_it := kept_digest(&d, context.temp_allocator, t, report_to_test)
		if !rendered_it {return}
		testing.expect_value(t, got, want)
		testing.expect_value(t, len(d.rows), len(other_rows))
		// The id that did not land is still to be read, and lands on resume.
		testing.expect(t, exec(&s, "DROP TRIGGER lose_commit"))
		if !stage_commit(t, &s, key, ours[:], "", nil) {return}
		expect_state(t, &s, key, 2, len(other_rows) + 1, 0, 1, "")
	}
}
