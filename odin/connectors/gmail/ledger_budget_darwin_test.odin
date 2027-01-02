#+test
#+build darwin
package gmail

// Stored budget rows that no run could have written, and the last recovery
// that one may still make. The ceiling test in ledger_darwin_test.odin calls
// these.

import "core:fmt"
import "core:testing"

// The budget row, each field typed as it is stored.
@(private)
RAW_BUDGET :: "SELECT quote(requests)||','||quote(bytes)||','||quote(refs)||','||quote(epoch)||','||quote(pend_requests)||','||quote(pend_bytes) FROM budgets"

@(private)
ZERO_BUDGET :: "UPDATE budgets SET requests=0,bytes=0,refs=0,epoch=0,pend_requests=0,pend_bytes=0"

// A reservation or counter that no run could have written, or a recovery whose
// epoch cannot move, is Storage. The row stays as it was and nothing dispatches.
@(private)
check_corrupt_reservations :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	l: Ledger
	if !testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok) {return}
	corrupt := [?]string {
		"pend_requests=1,pend_bytes=-10",
		// Without the check, recovery would take 10 from what is already spent.
		"requests=5,bytes=100,pend_requests=1,pend_bytes=-10",
		"pend_requests=2,pend_bytes=1",
		"pend_requests=0,pend_bytes=1",
		"pend_requests=1,pend_bytes=0",
		fmt.tprintf("bytes=%d,pend_requests=1,pend_bytes=11", MAX_RESPONSE_TOTAL - 10),
		fmt.tprintf("requests=%d,pend_requests=1,pend_bytes=10", MAX_REQUESTS),
		"requests='x'",
		"bytes='x'",
		"bytes=x'3132'",
		"refs=1.5",
		"epoch='x'",
		"pend_requests=0.5",
		"pend_bytes='x'",
		"epoch=9223372036854775807,pend_requests=1,pend_bytes=10",
	}
	for fields in corrupt {
		if !testing.expect(t, exec(&s, ZERO_BUDGET), "zero") {return}
		if !testing.expect(t, exec(&s, fmt.tprintf("UPDATE budgets SET %s", fields)), fields) {return}
		before, held := kept_record(&s, RAW_BUDGET, context.temp_allocator, t, report_to_test)
		if !held {return}
		other: Ledger
		testing.expectf(t, ledger_begin(&other, &s, key, 0) == .Storage && other == {}, "%s was accepted", fields)
		granted, rst := ledger_reserve(&l, 10)
		testing.expectf(t, rst != .Ok && granted == 0, "%s dispatched", fields)
		after, kept := kept_record(&s, RAW_BUDGET, context.temp_allocator, t, report_to_test)
		if !kept {return}
		testing.expectf(t, after == before, "%s: %s became %s", fields, before, after)
	}
}

// The last epoch that can be reached, and a reservation that takes all that is
// left: each recovery charges once.
@(private)
check_last_recovery :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	seed: Ledger
	if !testing.expect_value(t, ledger_begin(&seed, &s, key, 0), Status.Ok) {return}
	if !testing.expect(t, exec(&s, "UPDATE budgets SET epoch=9223372036854775806")) {return}
	holder, next: Ledger
	if !testing.expect_value(t, ledger_begin(&holder, &s, key, 0), Status.Ok) {return}
	_, rst := ledger_reserve(&holder, 500)
	if !testing.expect_value(t, rst, Status.Ok) {return}
	if !testing.expect_value(t, ledger_begin(&next, &s, key, 0), Status.Ok) {return}
	testing.expect_value(t, next.epoch, u64(max(i64)))
	expect_usage(t, &s, key, 1, 500, 0, 0, 0)
	_, rst = ledger_reserve(&next, 100)
	if !testing.expect_value(t, rst, Status.Ok) {return}
	testing.expect_value(t, ledger_settle(&holder, 10, false), Status.Stale)
	expect_usage(t, &s, key, 1, 500, 0, 1, 100)
	testing.expect_value(t, ledger_settle(&next, 40, false), Status.Ok)
	expect_usage(t, &s, key, 2, 540, 0, 0, 0)

	if !testing.expect(t, exec(&s, ZERO_BUDGET), "zero") {return}
	last := fmt.tprintf("UPDATE budgets SET requests=%d,bytes=%d,pend_requests=1,pend_bytes=10", MAX_REQUESTS - 1, MAX_RESPONSE_TOTAL - 10)
	if !testing.expect(t, exec(&s, last)) {return}
	for _ in 0 ..< 2 {
		l: Ledger
		testing.expect_value(t, ledger_begin(&l, &s, key, 0), Status.Ok)
		testing.expect_value(t, l.epoch, u64(1))
		expect_usage(t, &s, key, MAX_REQUESTS, MAX_RESPONSE_TOTAL, 0, 0, 0)
	}
}

// The primary result code of a refused constraint.
@(private = "file")
SQLITE_CONSTRAINT :: 19

// Whether COMMIT is refused by a constraint and for no other reason. Fixed SQL:
// no copy of it can fail and stand for the refusal.
@(private = "file")
deferred_key_refuses :: proc(s: ^Store) -> bool {
	return sqlite3_exec(s.db, "COMMIT", nil, nil, nil) == SQLITE_CONSTRAINT
}

// One read of the budget row, which has to hold exactly want, the epoch
// included. False, after one report: nothing may follow.
@(private = "file")
row_unchanged :: proc(calls: ^Calls, s: ^Store, key: string, want: Usage, loc := #caller_location) -> bool {
	u, st := usage_read(s, key)
	return calls_step(calls, st == .Ok && u == want, "the pending row is not as it was left", loc)
}

// A ledger left over from an earlier use. No field may survive a failed begin.
@(private = "file")
STALE_MARK :: 9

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

@(private)
failed_begin_publishes_nothing :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(path, true)
	defer store_close(&s)
	if !calls_step(calls, st == .Ok, "the store does not open") {return}
	if !calls_step(calls, store_create(&s, key) == .Ok, "there is no new head") {return}
	// A COMMIT outside a transaction fails for another reason than the key.
	testing.expect(t, !deferred_key_refuses(&s))

	// A nested BEGIN fails and the outer transaction stays open.
	if !calls_step(calls, exec(&s, "BEGIN IMMEDIATE"), "there is no outer transaction") {return}
	expect_refused_begin(t, &s, key)
	if !calls_step(calls, exec(&s, "ROLLBACK"), "the outer transaction was ended") {return}

	if !calls_step(calls, exec(&s, "CREATE TRIGGER fail_insert BEFORE INSERT ON budgets BEGIN SELECT RAISE(ABORT,'injected'); END"), "no trigger") {return}
	expect_refused_begin(t, &s, key)
	if !no_budget(&s, key, calls.data, calls.report) {return}
	if !calls_step(calls, exec(&s, "DROP TRIGGER fail_insert"), "the trigger stays") {return}

	// Leave one open reservation of 500 bytes for recovery to charge.
	holder: Ledger
	if !calls_step(calls, ledger_begin(&holder, &s, key, 0) == .Ok, "the ledger does not begin") {return}
	granted, rst := ledger_reserve(&holder, 500)
	if !calls_step(calls, rst == .Ok && granted == 500, "there is no reservation") {return}
	before, bst := usage_read(&s, key)
	pending := Usage{epoch = holder.epoch, pend_requests = 1, pend_bytes = 500}
	if !calls_step(calls, bst == .Ok && before == pending, "the reservation is not read") {return}

	if !calls_step(calls, exec(&s, "CREATE TRIGGER fail_recover BEFORE UPDATE ON budgets BEGIN SELECT RAISE(ABORT,'injected'); END"), "no trigger") {return}
	expect_refused_begin(t, &s, key)
	if !row_unchanged(calls, &s, key, before) {return}
	if !calls_step(calls, exec(&s, "DROP TRIGGER fail_recover"), "the trigger stays") {return}

	// A negative count is a corrupt row. Recovery before the check rolls back.
	if !calls_step(calls, exec(&s, "UPDATE budgets SET refs=-1"), "no bad row") {return}
	expect_refused_begin(t, &s, key)
	if !calls_step(calls, exec(&s, "UPDATE budgets SET refs=0"), "the row stays bad") {return}
	if !row_unchanged(calls, &s, key, before) {return}

	// Every statement succeeds and only COMMIT fails on the deferred key.
	for sql in ([]string {
		"PRAGMA foreign_keys=ON",
		"CREATE TABLE nowhere(id INTEGER PRIMARY KEY)",
		"CREATE TABLE pin(id INTEGER PRIMARY KEY REFERENCES nowhere(id) DEFERRABLE INITIALLY DEFERRED)",
		"CREATE TRIGGER fail_commit AFTER UPDATE ON budgets BEGIN INSERT INTO pin(id) VALUES(1); END",
		"BEGIN IMMEDIATE",
		"UPDATE budgets SET refs=refs",
	}) {
		if !calls_step(calls, exec(&s, sql), "the deferred key is not set up") {return}
	}
	if !calls_step(calls, deferred_key_refuses(&s), "the control commit is not refused by the key") {return}
	if !calls_step(calls, exec(&s, "ROLLBACK"), "the control transaction stays") {return}
	expect_refused_begin(t, &s, key)
	if !expect_unlocked(calls, path) {return}
	if !row_unchanged(calls, &s, key, before) {return}
	if !calls_step(calls, exec(&s, "DROP TRIGGER fail_commit"), "the trigger stays") {return}

	// The same handle now recovers once and publishes every field.
	l: Ledger
	if !calls_step(calls, ledger_begin(&l, &s, key, 0) == .Ok, "the recovery does not begin") {return}
	testing.expect_value(t, l, Ledger{store = &s, key = key, epoch = before.epoch + 1, active = true})
	expect_usage(t, &s, key, 1, 500, 0, 0, 0)
}
