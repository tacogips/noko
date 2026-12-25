#+test
#+build darwin
package gmail

// Durable behaviour over the pinned Hako SQLite archive. Every test opens real
// database files under the private TMPDIR of the run, reopens them with fresh
// handles and reads back what survived. Failures are injected with triggers and
// a deferred foreign key inside the same SQLite, so the store code under test
// is the production code and nothing is replaced.

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"

@(private = "file")
test_key :: proc() -> string {
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	return collection_key("p1", req, context.temp_allocator)
}

@(private = "file")
db_path :: proc(root: string) -> string {
	return fmt.tprintf("%s/gmail.db", root)
}

@(private = "file")
loaded :: proc(t: ^testing.T, s: ^Store, key: string) -> Collection {
	c, found, st := store_load(s, key, context.allocator)
	testing.expect(t, found)
	testing.expect_value(t, st, Status.Ok)
	return c
}

@(private = "file")
expect_state :: proc(t: ^testing.T, s: ^Store, key: string, gen: u64, rows, atts, consumed: int, cursor: string) {
	c := loaded(t, s, key)
	defer collection_destroy(&c)
	testing.expect_value(t, c.gen, gen)
	testing.expect_value(t, len(c.rows), rows)
	testing.expect_value(t, len(c.attachments), atts)
	testing.expect_value(t, len(c.cursors), consumed)
	testing.expect_value(t, c.cursor, cursor)
}

// One page staged in memory against the durable head and not yet written.
@(private = "file")
Staged :: struct {
	coll:   Collection,
	page:   Page,
	before: u64,
}

@(private = "file")
stage :: proc(t: ^testing.T, s: ^Store, key: string, rows: []Item, next: string, atts: []Attachment) -> Staged {
	c := loaded(t, s, key)
	// The page borrows its cursor, so it must not point into c.
	pg := Page {
		gen         = c.gen,
		cursor      = strings.clone(c.cursor, context.temp_allocator),
		items       = rows,
		next        = next,
		attachments = atts,
	}
	before := c.gen
	testing.expect_value(t, page_commit(&c, pg, .Granted, false), Status.Ok)
	return Staged{c, pg, before}
}

// stage_commit stages one page and writes it. uncertain is the store's own
// report that the commit may or may not be durable.
@(private = "file")
stage_commit :: proc(t: ^testing.T, s: ^Store, key: string, rows: []Item, next: string, atts: []Attachment) -> (st: Status, uncertain: bool) {
	staged := stage(t, s, key, rows, next, atts)
	defer collection_destroy(&staged.coll)
	return store_commit_page(s, key, staged.before, staged.page, &staged.coll)
}

@(private = "file")
expect_usage :: proc(t: ^testing.T, s: ^Store, key: string, requests, bytes, refs, pend_requests, pend_bytes: u64) {
	u, st := usage_read(s, key)
	testing.expect_value(t, st, Status.Ok)
	testing.expect_value(t, u.requests, requests)
	testing.expect_value(t, u.bytes, bytes)
	testing.expect_value(t, u.refs, refs)
	testing.expect_value(t, u.pend_requests, pend_requests)
	testing.expect_value(t, u.pend_bytes, pend_bytes)
}

@(test)
store_persists_attachments_and_reloads_the_same_digest_after_reopen :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key := test_key()
	want := ""
	{
		s, st := store_open(path, true)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		testing.expect_value(t, store_create(&s, key), Status.Ok)
		first := [?]Attachment{att_of("A", "att1", "1"), att_of("B", "p.1", "1")}
		wrote, uncertain := stage_commit(t, &s, key, {item_of("A", "t1"), item_of("B", "t1")}, "p2", first[:])
		testing.expect_value(t, wrote, Status.Ok)
		testing.expect(t, !uncertain)
		// Page two repeats A with other attachments and adds C. Only C keeps its own.
		changed := att_of("A", "att1", "1")
		changed.summary = "changed"
		second := [?]Attachment{changed, att_of("A", "att2", "2"), att_of("C", "att1", "1")}
		wrote, uncertain = stage_commit(t, &s, key, {item_of("A", "t1"), item_of("C", "t2")}, "", second[:])
		testing.expect_value(t, wrote, Status.Ok)
		testing.expect(t, !uncertain)
		c := loaded(t, &s, key)
		defer collection_destroy(&c)
		want = digest(&c, context.temp_allocator)
	}
	// A read only handle opened later sees exactly the committed prefix.
	r, rst := store_open(path, false)
	testing.expect_value(t, rst, Status.Ok)
	defer store_close(&r)
	d := loaded(t, &r, key)
	defer collection_destroy(&d)
	testing.expect_value(t, digest(&d, context.temp_allocator), want)
	testing.expect_value(t, d.gen, u64(2))
	testing.expect(t, d.done)
	testing.expect_value(t, len(d.rows), 3)
	testing.expect_value(t, len(d.attachments), 3)
	at, found := find_attachment(&d, "A", "att1")
	testing.expect(t, found)
	testing.expect_value(t, d.attachments[at].summary, "abc")
	testing.expect_value(t, d.attachments[at].status, Part_Status.Extracted)
	_, extra := find_attachment(&d, "A", "att2")
	testing.expect(t, !extra)
	testing.expect(t, strings.contains(want, `"attachments":[`))

	// A stored row that does not parse is a storage failure, never a skipped row.
	w, wst := store_open(path, true)
	testing.expect_value(t, wst, Status.Ok)
	defer store_close(&w)
	corrupt := [?]string {
		"UPDATE attachments SET status='bogus' WHERE message='A'",
		"UPDATE attachments SET status='extracted' WHERE message='A'; UPDATE attachments SET size=-1 WHERE message='A'",
		"UPDATE attachments SET size=2147483648 WHERE message='A'",
	}
	for sql in corrupt {
		testing.expectf(t, exec(&w, sql), "setup %s", sql)
		_, loaded_back, lst := store_load(&w, key, context.allocator)
		testing.expectf(t, !loaded_back && lst == .Storage, "%s gave %v", sql, lst)
	}
}

@(test)
injected_write_failure_before_commit_rolls_back_rows_attachments_and_cursors :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key := test_key()
	s, st := store_open(db_path(root), true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	atts := [?]Attachment{att_of("A", "att1", "1")}

	// The second row fails after the head and the first row were written.
	testing.expect(t, exec(&s, "CREATE TRIGGER fail_row BEFORE INSERT ON rows WHEN NEW.id='bad' BEGIN SELECT RAISE(ABORT,'injected'); END"))
	wrote, uncertain := stage_commit(t, &s, key, {item_of("A", "t1"), item_of("bad", "t1")}, "p2", atts[:])
	testing.expect_value(t, wrote, Status.Storage)
	testing.expect(t, !uncertain)
	expect_state(t, &s, key, 0, 0, 0, 0, "")
	testing.expect(t, exec(&s, "DROP TRIGGER fail_row"))

	// An attachment fails after its row was written.
	testing.expect(t, exec(&s, "CREATE TRIGGER fail_att BEFORE INSERT ON attachments WHEN NEW.att='boom' BEGIN SELECT RAISE(ABORT,'injected'); END"))
	boom := [?]Attachment{att_of("A", "boom", "1")}
	wrote, uncertain = stage_commit(t, &s, key, {item_of("A", "t1")}, "p2", boom[:])
	testing.expect_value(t, wrote, Status.Storage)
	testing.expect(t, !uncertain)
	expect_state(t, &s, key, 0, 0, 0, 0, "")
	testing.expect(t, exec(&s, "DROP TRIGGER fail_att"))

	// A good page lands, then later failures leave it exactly as it was.
	wrote, uncertain = stage_commit(t, &s, key, {item_of("A", "t1")}, "p2", atts[:])
	testing.expect_value(t, wrote, Status.Ok)
	testing.expect(t, !uncertain)
	expect_state(t, &s, key, 1, 1, 1, 0, "p2")
	next_atts := [?]Attachment{att_of("B", "att1", "1")}
	testing.expect(t, exec(&s, "CREATE TRIGGER fail_cursor BEFORE INSERT ON cursors BEGIN SELECT RAISE(ABORT,'injected'); END"))
	wrote, uncertain = stage_commit(t, &s, key, {item_of("B", "t1")}, "p3", next_atts[:])
	testing.expect_value(t, wrote, Status.Storage)
	testing.expect(t, !uncertain)
	expect_state(t, &s, key, 1, 1, 1, 0, "p2")
	testing.expect(t, exec(&s, "DROP TRIGGER fail_cursor"))
	testing.expect(t, exec(&s, "CREATE TRIGGER fail_head BEFORE UPDATE ON heads BEGIN SELECT RAISE(ABORT,'injected'); END"))
	wrote, uncertain = stage_commit(t, &s, key, {item_of("B", "t1")}, "p3", next_atts[:])
	testing.expect_value(t, wrote, Status.Storage)
	testing.expect(t, !uncertain)
	expect_state(t, &s, key, 1, 1, 1, 0, "p2")
	testing.expect(t, exec(&s, "DROP TRIGGER fail_head"))

	// Nothing of the failed pages lingers. The same page now commits once.
	wrote, uncertain = stage_commit(t, &s, key, {item_of("B", "t1")}, "p3", next_atts[:])
	testing.expect_value(t, wrote, Status.Ok)
	testing.expect(t, !uncertain)
	expect_state(t, &s, key, 2, 2, 2, 1, "p3")
}

@(test)
busy_writer_is_refused_without_writing_and_the_page_commits_later :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key := test_key()
	a, ast := store_open(db_path(root), true)
	testing.expect_value(t, ast, Status.Ok)
	defer store_close(&a)
	b, bst := store_open(db_path(root), true)
	testing.expect_value(t, bst, Status.Ok)
	defer store_close(&b)
	testing.expect_value(t, store_create(&a, key), Status.Ok)
	// Another writer holds the database for longer than the busy timeout.
	testing.expect(t, exec(&b, "BEGIN IMMEDIATE"))
	wrote, uncertain := stage_commit(t, &a, key, {item_of("A", "t1")}, "p2", nil)
	testing.expect_value(t, wrote, Status.Storage)
	// A refused BEGIN wrote nothing, so the outcome is known, not uncertain.
	testing.expect(t, !uncertain)
	testing.expect(t, exec(&b, "ROLLBACK"))
	expect_state(t, &a, key, 0, 0, 0, 0, "")
	wrote, uncertain = stage_commit(t, &a, key, {item_of("A", "t1")}, "p2", nil)
	testing.expect_value(t, wrote, Status.Ok)
	testing.expect(t, !uncertain)
	expect_state(t, &b, key, 1, 1, 0, 0, "p2")
}

@(test)
lost_commit_is_reconciled_from_the_durable_head_on_a_fresh_handle :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key := test_key()
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	// Staged pages borrow these rows until the end of the test.
	rows_a := [?]Item{item_of("A", "t1")}
	rows_b := [?]Item{item_of("B", "t1")}
	rows_lost := [?]Item{item_of("lost", "t1")}

	// The page landed and its reply was lost. A reopened handle proves it.
	landed := stage(t, &s, key, rows_a[:], "p2", nil)
	defer collection_destroy(&landed.coll)
	wrote, uncertain := store_commit_page(&s, key, landed.before, landed.page, &landed.coll)
	testing.expect_value(t, wrote, Status.Ok)
	testing.expect(t, !uncertain)
	f1, f1st := store_open(path, true)
	testing.expect_value(t, f1st, Status.Ok)
	defer store_close(&f1)
	testing.expect_value(t, store_reconcile(&f1, key, landed.before, landed.page), Status.Ok)
	// A head that holds another continuation than the page is not this page.
	other_next := landed.page
	other_next.next = "zzz"
	testing.expect_value(t, store_reconcile(&f1, key, landed.before, other_next), Status.Stale)
	ended := landed.page
	ended.next = ""
	testing.expect_value(t, store_reconcile(&f1, key, landed.before, ended), Status.Stale)

	// A page that never landed: the head did not move, so the read repeats.
	never := stage(t, &s, key, rows_b[:], "p3", nil)
	defer collection_destroy(&never.coll)
	testing.expect_value(t, store_reconcile(&f1, key, never.before, never.page), Status.Storage)
	expect_state(t, &f1, key, 1, 1, 0, 0, "p2")
	// The head moved past the page. Another writer got further.
	wrote, uncertain = store_commit_page(&s, key, never.before, never.page, &never.coll)
	testing.expect_value(t, wrote, Status.Ok)
	testing.expect(t, !uncertain)
	testing.expect_value(t, store_reconcile(&f1, key, landed.before, landed.page), Status.Stale)
	// A page the head does not know at all.
	testing.expect_value(t, store_reconcile(&f1, "no-such-key", 0, landed.page), Status.Storage)
	expect_state(t, &f1, key, 2, 2, 0, 1, "p3")

	// A real failed COMMIT. A deferred foreign key is violated at the end of the
	// transaction, so every statement succeeds and only COMMIT fails. The store
	// must report the outcome as uncertain and leave the head where it was.
	testing.expect(t, exec(&s, "PRAGMA foreign_keys=ON"))
	testing.expect(t, exec(&s, "CREATE TABLE nowhere(id INTEGER PRIMARY KEY)"))
	testing.expect(t, exec(&s, "CREATE TABLE pin(id INTEGER PRIMARY KEY REFERENCES nowhere(id) DEFERRABLE INITIALLY DEFERRED)"))
	testing.expect(t, exec(&s, "CREATE TRIGGER lose_commit AFTER INSERT ON rows WHEN NEW.id='lost' BEGIN INSERT INTO pin(id) VALUES(1); END"))
	doomed := stage(t, &s, key, rows_lost[:], "p4", nil)
	defer collection_destroy(&doomed.coll)
	wrote, uncertain = store_commit_page(&s, key, doomed.before, doomed.page, &doomed.coll)
	testing.expect_value(t, wrote, Status.Storage)
	testing.expect(t, uncertain)
	f2, f2st := store_open(path, true)
	testing.expect_value(t, f2st, Status.Ok)
	defer store_close(&f2)
	testing.expect_value(t, store_reconcile(&f2, key, doomed.before, doomed.page), Status.Storage)
	expect_state(t, &f2, key, 2, 2, 0, 1, "p3")
	// With the fault removed the same page commits and reconciles as landed.
	testing.expect(t, exec(&s, "DROP TRIGGER lose_commit"))
	testing.expect(t, exec(&s, "PRAGMA foreign_keys=OFF"))
	retry := stage(t, &s, key, rows_lost[:], "p4", nil)
	defer collection_destroy(&retry.coll)
	wrote, uncertain = store_commit_page(&s, key, retry.before, retry.page, &retry.coll)
	testing.expect_value(t, wrote, Status.Ok)
	testing.expect(t, !uncertain)
	testing.expect_value(t, store_reconcile(&f2, key, retry.before, retry.page), Status.Ok)
	expect_state(t, &f2, key, 3, 3, 0, 2, "p4")

	reconcile_returns_the_borrow_only_when_proven(t)
}

@(test)
reservation_survives_a_crash_and_is_charged_in_full_on_recovery :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key := test_key()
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
	key := test_key()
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
}

@(test)
reservation_refuses_other_holders_a_moved_head_and_a_finished_collection :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key := test_key()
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
	c := loaded(t, &s1, key)
	defer collection_destroy(&c)
	testing.expect_value(t, publish(&s1, key, &c, {"A"}, "p2"), Status.Ok)
	_, rst = ledger_reserve(&l1, 10)
	testing.expect_value(t, rst, Status.Stale)
	expect_usage(t, &s1, key, 2, 50, 0, 0, 0)
	l1.gen = c.gen
	_, rst = ledger_reserve(&l1, 10)
	testing.expect_value(t, rst, Status.Ok)
	testing.expect_value(t, ledger_settle(&l1, 10, false), Status.Ok)

	// A finished collection dispatches nothing more.
	testing.expect_value(t, publish(&s1, key, &c, {"B"}, ""), Status.Ok)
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
	key := test_key()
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
	when FIXTURE {reused_host_stays_empty_with_a_provider(t)}
}

// Ownership scenarios. They run inside the tests above, so the declared test
// counts of the gate stay exact.

// A ledger left over from an earlier use. No field may survive a failed begin.
@(private = "file")
STALE_MARK :: 9

@(private = "file")
expect_unlocked :: proc(t: ^testing.T, path: string) {
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect(t, exec(&s, "BEGIN EXCLUSIVE"), "a transaction or lock lingers")
	testing.expect(t, exec(&s, "ROLLBACK"))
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
	key := test_key()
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
	_, absent := usage_read(&s, key)
	testing.expect_value(t, absent, Status.Storage)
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
	expect_unlocked(t, path)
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

// reconcile_commit detaches the borrow and returns it only for a proven page.
@(private = "file")
reconcile_returns_the_borrow_only_when_proven :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key := test_key()
	env := Env{store_root = root}
	s, st := store_open(db_path(root), true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	l: Ledger
	testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok)
	rows := [?]Item{item_of("A", "t1")}
	staged := stage(t, &s, key, rows[:], "p2", nil)
	defer collection_destroy(&staged.coll)
	published := l

	// The page never landed.
	testing.expect_value(t, reconcile_commit(&env, &s, &l, key, staged.before, staged.page), Status.Storage)
	testing.expect_value(t, l, Ledger{})
	l = published
	wrote, _ := store_commit_page(&s, key, staged.before, staged.page, &staged.coll)
	testing.expect_value(t, wrote, Status.Ok)
	// The page landed. The borrow returns unchanged, with no second recovery.
	testing.expect_value(t, reconcile_commit(&env, &s, &l, key, staged.before, staged.page), Status.Ok)
	testing.expect_value(t, l, published)
	// Another continuation is not this page.
	other := staged.page
	other.next = "zzz"
	testing.expect_value(t, reconcile_commit(&env, &s, &l, key, staged.before, other), Status.Stale)
	testing.expect_value(t, l, Ledger{})
	// The reopen fails under a missing directory.
	l = published
	env.store_root = fmt.tprintf("%s/missing", root)
	testing.expect_value(t, reconcile_commit(&env, &s, &l, key, staged.before, staged.page), Status.Storage)
	testing.expect_value(t, l, Ledger{})
}

@(private = "file")
HOST_NOW :: 10
@(private = "file")
HOST_EXPIRY :: 1_000_000
@(private = "file")
HOST_OPS := [?]Operation{.Collect, .Resume, .Messages_List, .Message_Get}

@(private = "file")
host_grants :: proc() -> (grants: [len(HOST_OPS)]Grant) {
	for op, i in HOST_OPS {
		grants[i] = Grant{account = "acct1", op = op, readonly = true, expires = HOST_EXPIRY, store_read = true, store_write = true}
	}
	return
}

// One collection run on a reused host. The host ledger must be empty after it.
@(private = "file")
host_run :: proc(t: ^testing.T, env: ^Env, command, q: string, want: Status, output := "", loc := #caller_location) {
	req, pst := parse({command, "--account", "acct1", "--q", q})
	testing.expect_value(t, pst, Status.Ok, loc = loc)
	out := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&out)
	testing.expect_value(t, run_collect(env, req, &out), want, loc = loc)
	testing.expect_value(t, env.ledger, Ledger{}, loc = loc)
	got := strings.to_string(out)
	testing.expectf(t, strings.contains(got, output) && (len(output) > 0 || len(got) == 0), "output %q", got, loc = loc)
}

// A second connection that holds a read lock. A writer can run every statement
// and then fails at COMMIT after the busy timeout.
@(private = "file")
hold_reader :: proc(t: ^testing.T, path: string) -> Store {
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	testing.expect(t, exec(&s, "BEGIN; SELECT count(*) FROM heads"))
	return s
}

@(private = "file")
release_reader :: proc(t: ^testing.T, s: ^Store) {
	testing.expect(t, exec(s, "ROLLBACK"))
	store_close(s)
}

// Exits that need no provider. They hold in both build configurations.
@(private = "file")
reused_host_stays_empty_without_a_provider :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key := test_key()
	grants := host_grants()
	ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
	env := Env{ctx = &ctx, store_root = root}
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)

	host_run(t, &env, "resume", "x", .Invalid)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	// The first budget row cannot commit.
	reader := hold_reader(t, path)
	host_run(t, &env, "resume", "x", .Storage)
	release_reader(t, &reader)
	_, absent := usage_read(&s, key)
	testing.expect_value(t, absent, Status.Storage)
	ctx.grants = nil
	host_run(t, &env, "resume", "x", .Denied)
	ctx.grants = grants[:]
	// No port means the first fetch fails after the ledger began.
	host_run(t, &env, "resume", "x", .Unimplemented)
	host_run(t, &env, "collect", "x", .Invalid)
	c := loaded(t, &s, key)
	defer collection_destroy(&c)
	testing.expect_value(t, publish(&s, key, &c, {"A"}, ""), Status.Ok)
	host_run(t, &env, "resume", "x", .Ok, `"pages":0,"messages":1,"complete":true`)
	testing.expect_value(t, env.requests, 0)
	testing.expect_value(t, env.bytes, 0)
	testing.expect_value(t, ctx.now, i64(HOST_NOW))
	expect_usage(t, &s, key, 0, 0, 0, 0, 0)
	expect_unlocked(t, path)
}

// Keeps the imports used when the provider is excluded.
@(private = "file")
_Socket :: net.TCP_Socket
@(private = "file")
_Worker :: thread.Thread

when FIXTURE {
	// Synthetic loopback provider. Page one lists ma and mb, page two mb and mc.
	// ma carries one three byte text attachment.
	@(private = "file")
	PAGE_ONE := `{"messages":[{"id":"ma","threadId":"t1"},{"id":"mb","threadId":"t1"}],"nextPageToken":"p2"}`
	@(private = "file")
	PAGE_TWO := `{"messages":[{"id":"mb","threadId":"t1"},{"id":"mc","threadId":"t2"}]}`
	@(private = "file")
	DETAIL_A := `{"id":"ma","threadId":"t1","snippet":"a","payload":{"partId":"","mimeType":"multipart/mixed","filename":"","body":{"size":0},"parts":[{"partId":"1","mimeType":"text/plain","filename":"n.txt","body":{"attachmentId":"a1","size":3}}]}}`
	@(private = "file")
	DETAIL_B := `{"id":"mb","threadId":"t1","snippet":"b"}`
	@(private = "file")
	DETAIL_C := `{"id":"mc","threadId":"t2","snippet":"c"}`
	@(private = "file")
	ENVELOPE := `{"size":3,"data":"YWJj"}`
	@(private = "file")
	FAILURE := `{}`

	@(private = "file")
	Provider :: struct {
		listener:  net.TCP_Socket,
		port:      int,
		worker:    ^thread.Thread,
		fail_from: string, // a target holding this text answers 500
		requests:  int,
		bytes:     int,
	}

	// Answers one connection. False ends the provider.
	@(private = "file")
	provider_answer :: proc(p: ^Provider, client: net.TCP_Socket) -> bool {
		buf: [8192]u8
		n := 0
		for n < len(buf) && !strings.contains(string(buf[:n]), "\r\n\r\n") {
			got, rerr := net.recv_tcp(client, buf[n:])
			if rerr != nil || got <= 0 {break}
			n += got
		}
		head := string(buf[:n])
		if strings.has_prefix(head, "GET /quit ") {return false}
		line := head[:max(strings.index(head, " HTTP/"), 0)]
		status, body := 200, FAILURE
		switch {
		case len(p.fail_from) > 0 && strings.contains(line, p.fail_from):
			status = 500
		case strings.contains(line, "/attachments/a1"):
			body = ENVELOPE
		case strings.contains(line, "/messages/ma?"):
			body = DETAIL_A
		case strings.contains(line, "/messages/mb?"):
			body = DETAIL_B
		case strings.contains(line, "/messages/mc?"):
			body = DETAIL_C
		case strings.contains(line, "pageToken=p2"):
			body = PAGE_TWO
		case:
			body = PAGE_ONE
		}
		// Counted before the reply, so the client reads settled totals.
		p.requests += 1
		p.bytes += len(body)
		reply: [1024]u8
		text := fmt.bprintf(reply[:], "HTTP/1.1 %d X\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", status, len(body), body)
		net.send_tcp(client, transmute([]u8)text)
		return true
	}

	@(private = "file")
	provider_serve :: proc(data: rawptr) {
		p := (^Provider)(data)
		for {
			client, _, aerr := net.accept_tcp(p.listener)
			if aerr != nil {return}
			more := provider_answer(p, client)
			net.close(client)
			if !more {return}
		}
	}

	@(private = "file")
	provider_start :: proc(t: ^testing.T, p: ^Provider) {
		listener, lerr := net.listen_tcp({address = net.IP4_Loopback, port = 0})
		if lerr != nil {testing.fail_now(t, "cannot listen on loopback")}
		bound, berr := net.bound_endpoint(listener)
		if berr != nil {testing.fail_now(t, "cannot read the loopback port")}
		p.listener = listener
		p.port = bound.port
		p.worker = thread.create_and_start_with_data(p, provider_serve)
	}

	@(private = "file")
	provider_stop :: proc(t: ^testing.T, p: ^Provider) {
		client, derr := net.dial_tcp(net.Endpoint{address = net.IP4_Loopback, port = p.port})
		if derr != nil {testing.fail_now(t, "cannot stop the provider")}
		quit := "GET /quit HTTP/1.1\r\n\r\n"
		net.send_tcp(client, transmute([]u8)quit)
		thread.join(p.worker)
		thread.destroy(p.worker)
		net.close(client)
		net.close(p.listener)
	}

	// One reused host and the totals its durable row must hold.
	@(private = "file")
	Host :: struct {
		env:      Env,
		provider: Provider,
		requests: u64, // settled requests of collection x
		bytes:    u64,
		refs:     u64,
	}

	// Runs once and checks dispatches, the host counters, the clock, the durable
	// row of collection x as a fresh handle reads it, and that no lock remains.
	@(private = "file")
	step_run :: proc(t: ^testing.T, h: ^Host, command: string, want: Status, dispatches: int, output := "", pending := 0, loc := #caller_location) {
		seen, sent, requests, now := h.provider.requests, h.provider.bytes, h.env.requests, h.env.ctx.now
		received := h.env.bytes
		host_run(t, &h.env, command, "x", want, output, loc)
		testing.expect_value(t, h.provider.requests - seen, dispatches, loc = loc)
		testing.expect_value(t, h.env.requests - requests, dispatches, loc = loc)
		testing.expect_value(t, h.env.ctx.now - now, i64(dispatches), loc = loc)
		// The host counts only bodies that were both successful and settled.
		if len(h.provider.fail_from) == 0 && pending == 0 {testing.expect_value(t, h.env.bytes - received, h.provider.bytes - sent, loc = loc)}
		if pending == 0 {
			h.requests += u64(dispatches)
			h.bytes += u64(h.provider.bytes - sent)
		}
		path := db_path(h.env.store_root)
		r, st := store_open(path, false)
		testing.expect_value(t, st, Status.Ok, loc = loc)
		defer store_close(&r)
		u, ust := usage_read(&r, test_key())
		testing.expect_value(t, ust, Status.Ok, loc = loc)
		testing.expect_value(t, u.requests, h.requests, loc = loc)
		testing.expect_value(t, u.bytes, h.bytes, loc = loc)
		testing.expect_value(t, u.refs, h.refs, loc = loc)
		testing.expect_value(t, u.pend_requests, u64(pending), loc = loc)
		expect_unlocked(t, path)
	}

	@(private = "file")
	reused_host_stays_empty_with_a_provider :: proc(t: ^testing.T) {
		root := make_root(t)
		defer drop_root(root)
		path := db_path(root)
		key := test_key()
		grants := host_grants()
		ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
		h := Host{env = {ctx = &ctx, token = "synthetic", store_root = root, step = 1}}
		provider_start(t, &h.provider)
		defer provider_stop(t, &h.provider)
		h.env.port = h.provider.port
		s, st := store_open(path, true)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		testing.expect_value(t, store_create(&s, key), Status.Ok)
		// Creates the zero budget row.
		ctx.grants = nil
		step_run(t, &h, "resume", .Denied, 0)
		ctx.grants = grants[:]

		// Budget refusal at the request ceiling.
		testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET requests=%d", MAX_REQUESTS)))
		h.requests = MAX_REQUESTS
		step_run(t, &h, "resume", .Limit, 0)
		testing.expect(t, exec(&s, "UPDATE budgets SET requests=0"))
		h.requests = 0

		// The reservation cannot commit, so nothing is sent.
		reader := hold_reader(t, path)
		host_run(t, &h.env, "resume", "x", .Storage)
		release_reader(t, &reader)
		testing.expect_value(t, h.provider.requests, 0)
		testing.expect_value(t, h.env.requests, 0)
		expect_usage(t, &s, key, 0, 0, 0, 0, 0)

		// The reference charge fails after the list reply was settled.
		testing.expect(t, exec(&s, "CREATE TRIGGER fail_refs BEFORE UPDATE OF refs ON budgets BEGIN SELECT RAISE(ABORT,'injected'); END"))
		step_run(t, &h, "resume", .Storage, 1)
		testing.expect(t, exec(&s, "DROP TRIGGER fail_refs"))

		// Settlement fails and leaves the list reservation open. The next run then
		// fails in recovery and sends nothing.
		testing.expect(t, exec(&s, "CREATE TRIGGER fail_settle BEFORE UPDATE ON budgets WHEN OLD.pend_requests=1 AND NEW.pend_requests=0 BEGIN SELECT RAISE(ABORT,'injected'); END"))
		step_run(t, &h, "resume", .Storage, 1, pending = 1)
		step_run(t, &h, "resume", .Storage, 0, pending = 1)
		testing.expect(t, exec(&s, "DROP TRIGGER fail_settle"))

		// Recovery charges the whole list reservation once. Then the provider fails.
		h.requests += 1
		h.bytes += MAX_LIST_BODY
		h.provider.fail_from = "messages?"
		step_run(t, &h, "resume", .Http, 1)
		h.provider.fail_from = ""

		// The page cannot be written. Its four reads and two references stay charged.
		testing.expect(t, exec(&s, "CREATE TRIGGER fail_page BEFORE INSERT ON rows BEGIN SELECT RAISE(ABORT,'injected'); END"))
		h.refs += 2
		step_run(t, &h, "resume", .Storage, 4)
		expect_state(t, &s, key, 0, 0, 0, 0, "")
		testing.expect(t, exec(&s, "DROP TRIGGER fail_page"))

		// Cancellation after one committed page.
		h.env.stop_after = 1
		h.refs += 2
		step_run(t, &h, "resume", .Cancelled, 4)
		h.env.stop_after = 0
		expect_state(t, &s, key, 1, 2, 1, 0, "p2")

		// A later read fails and the committed prefix stays.
		h.provider.fail_from = "/messages/mc?"
		h.refs += 2
		step_run(t, &h, "resume", .Http, 2)
		h.provider.fail_from = ""
		expect_state(t, &s, key, 1, 2, 1, 0, "p2")

		h.refs += 2
		step_run(t, &h, "resume", .Ok, 2, `"pages":1,"messages":3,"complete":true`)
		expect_state(t, &s, key, 2, 3, 1, 1, "")
		step_run(t, &h, "resume", .Ok, 0, `"pages":0,"messages":3,"complete":true`)

		// Two pages in one run. Six reads cover both lists, three details and one part.
		seen := h.provider.requests
		host_run(t, &h.env, "collect", "y", .Ok, `"pages":2,"messages":3,"complete":true`)
		testing.expect_value(t, h.provider.requests - seen, 6)
	}
}
