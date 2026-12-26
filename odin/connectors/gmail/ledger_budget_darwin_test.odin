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
raw_budget :: proc(t: ^testing.T, s: ^Store) -> string {
	h, ok := prepare(s, "SELECT quote(requests)||','||quote(bytes)||','||quote(refs)||','||quote(epoch)||','||quote(pend_requests)||','||quote(pend_bytes) FROM budgets")
	if !testing.expect(t, ok) {return ""}
	defer sqlite3_finalize(h.h)
	if !testing.expect_value(t, sqlite3_step(h.h), i32(SQLITE_ROW)) {return ""}
	return col_text(h, 0, context.temp_allocator)
}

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
		before := raw_budget(t, &s)
		other: Ledger
		testing.expectf(t, ledger_begin(&other, &s, key, 0) == .Storage && other == {}, "%s was accepted", fields)
		granted, rst := ledger_reserve(&l, 10)
		testing.expectf(t, rst != .Ok && granted == 0, "%s dispatched", fields)
		testing.expectf(t, raw_budget(t, &s) == before, "%s: %s became %s", fields, before, raw_budget(t, &s))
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
