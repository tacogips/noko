#+test
#+build darwin
package gmail

// What a stored head, history or continuation must be before a resume or a
// write builds on it. The tests in store_darwin_test.odin call these.

import "core:fmt"
import "core:testing"

// A digest that fails to render or to be kept is reported before any comparison.
@(private)
check_kept_digests :: proc(t: ^testing.T) {
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	if !testing.expect_value(t, page_commit(&c, Page{items = items("A")}, .Granted, false), Status.Ok) {return}
	Row :: struct {
		a, b:    bool, // refuse keeping this digest
		reports: int,
	}
	for row in ([]Row{{false, false, 0}, {true, false, 1}, {false, true, 1}, {true, true, 2}}) {
		first := Flaky{backing = context.temp_allocator, fail_at = 1 if row.a else 0}
		second := Flaky{backing = context.temp_allocator, fail_at = 1 if row.b else 0}
		reports := 0
		same := same_digests(&c, &c, flaky_allocator(&first), flaky_allocator(&second), &reports, count_report)
		testing.expectf(t, same == (row.reports == 0) && reports == row.reports, "%v %v: %v after %d reports", row.a, row.b, same, reports)
	}
	// The scratch of the rendering itself.
	scratch := Flaky{backing = context.temp_allocator, fail_at = 1}
	reports := 0
	text: string
	rendered_it: bool
	{
		context.temp_allocator = flaky_allocator(&scratch)
		text, rendered_it = kept_digest(&c, context.allocator, &reports, count_report)
	}
	testing.expect(t, !rendered_it && text == "" && reports == 1 && scratch.refused > 0)
}

// The stored head row of the only collection, typed as it is stored.
@(private)
raw_head :: proc(t: ^testing.T, s: ^Store) -> string {
	h, ok := prepare(s, "SELECT quote(gen)||'|'||quote(cursor)||'|'||quote(done)||'|'||quote(calls) FROM heads")
	if !testing.expect(t, ok) {return ""}
	defer sqlite3_finalize(h.h)
	if !testing.expect_value(t, sqlite3_step(h.h), i32(SQLITE_ROW)) {return ""}
	return col_text(h, 0, context.temp_allocator)
}

// A head with an impossible field is Storage: nothing is published and a resume
// sends nothing.
@(private)
check_corrupt_head :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	// The clean heads: before the first page, between pages and at the end.
	initial, ifound, ist := store_load(&s, key, context.allocator)
	defer collection_destroy(&initial)
	if !headed(t, ifound, ist) {return}
	if !stage_commit(t, &s, key, {item_of("A", "t1")}, "p2", nil) {return}
	expect_state(t, &s, key, 1, 1, 0, 0, "p2")

	grants := host_grants()
	ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
	env := Env{ctx = &ctx, store_root = root}
	corrupt := [?]string {
		"done=2",
		"done=1", // the end with a page still named
		"done='x'",
		"gen=-1",
		"gen='1x'",
		"gen=0", // a next page before the first one
		"gen=0,cursor='',done=1",
		"calls=-1",
		"calls=2.5",
		"version=1.5",
		"cursor=''",
	}
	for fields in corrupt {
		if !testing.expect(t, exec(&s, "UPDATE heads SET version=1,gen=1,cursor='p2',done=0,calls=0"), "restore") {return}
		if !testing.expect(t, exec(&s, fmt.tprintf("UPDATE heads SET %s", fields)), fields) {return}
		c, found, lst := store_load(&s, key, context.allocator)
		testing.expectf(t, !found && lst == .Storage, "%s gave %v", fields, lst)
		collection_destroy(&c)
		host_run(t, &env, "resume", "x", .Storage)
		testing.expect_value(t, env.requests, 0)
	}
	if !testing.expect(t, exec(&s, "UPDATE heads SET version=1,gen=1,cursor='p2',done=0,calls=0"), "restore") {return}
	if !stage_commit(t, &s, key, {item_of("B", "t1")}, "", nil) {return}
	expect_state(t, &s, key, 2, 2, 0, 1, "")
}

// A cursor stored as a BLOB copies out as the same text but compares unequal in
// SQL: a consumed page would be offered again and a charged page could never be
// written. Both loads are Storage before anything is published, charged or sent.
@(private)
check_blob_cursors :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	grants := host_grants()
	ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
	env := Env{ctx = &ctx, store_root = root}

	// The head alone: one consumed page, p2 next.
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	if !stage_commit(t, &s, key, {item_of("A", "t1")}, "p2", nil) {return}
	if !testing.expect(t, exec(&s, "UPDATE heads SET cursor=x'7032'"), "corrupt") {return}
	expect_refused_load(t, &s, &env, key, "head")
	if !testing.expect(t, exec(&s, "UPDATE heads SET cursor='p2'"), "restore") {return}

	// A consumed cursor behind a sound one, so the first row loads.
	if !stage_commit(t, &s, key, {item_of("B", "t1")}, "p3", nil) {return}
	if !stage_commit(t, &s, key, {item_of("C", "t1")}, "p4", nil) {return}
	if !testing.expect(t, exec(&s, "UPDATE cursors SET tok=x'7032' WHERE tok='p3'"), "corrupt") {return}
	{
		h, ok := prepare(&s, "SELECT group_concat(typeof(tok)) FROM (SELECT tok FROM cursors ORDER BY tok)")
		if !testing.expect(t, ok) {return}
		defer sqlite3_finalize(h.h)
		if !testing.expect_value(t, sqlite3_step(h.h), i32(SQLITE_ROW)) {return}
		if !testing.expect_value(t, col_text(h, 0, context.temp_allocator), "text,blob") {return}
	}
	expect_refused_load(t, &s, &env, key, "history")
	if !testing.expect(t, exec(&s, "UPDATE cursors SET tok='p3' WHERE typeof(tok)='blob'"), "restore") {return}
	{
		c, found, lst := store_load(&s, key, context.allocator)
		defer collection_destroy(&c)
		if !headed(t, found, lst) {return}
		testing.expect_value(t, commit_only(&c, nil, "p3", nil), Status.Cycle)
	}
	if !stage_commit(t, &s, key, {item_of("D", "t1")}, "", nil) {return}
}

// Nothing is loaded, sent or budgeted. The budget rows are counted directly,
// since usage_read answers Storage for bad data too.
@(private = "file")
expect_refused_load :: proc(t: ^testing.T, s: ^Store, env: ^Env, key, name: string) {
	c, found, lst := store_load(s, key, context.allocator)
	testing.expectf(t, !found && lst == .Storage && len(c.rows) == 0 && len(c.cursors) == 0, "%s gave %v", name, lst)
	collection_destroy(&c)
	host_run(t, env, "resume", "x", .Storage)
	testing.expect_value(t, env.requests, 0)
	h, ok := prepare(s, "SELECT count(*) FROM budgets WHERE key=?1")
	if !testing.expect(t, ok) {return}
	defer sqlite3_finalize(h.h)
	if !testing.expect(t, bind_text(h, 1, key)) {return}
	if !testing.expect_value(t, sqlite3_step(h.h), i32(SQLITE_ROW)) {return}
	testing.expectf(t, sqlite3_column_int64(h.h, 0) == 0, "%s made a budget row", name)
}

// A history that could hide a cycle stops a resume before the ledger and any
// read. The load itself still shows it, as replay needs.
@(private)
check_cursor_history :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	key, keyed := test_key(t)
	if !keyed {return}
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	if !stage_commit(t, &s, key, {item_of("A", "t1")}, "p2", nil) {return}
	if !stage_commit(t, &s, key, {item_of("B", "t1")}, "p3", nil) {return}

	restore :: "DELETE FROM cursors; INSERT INTO cursors(key,tok) SELECT key,'p2' FROM heads"
	grants := host_grants()
	ctx := Context{principal = "p1", grants = grants[:], now = HOST_NOW}
	env := Env{ctx = &ctx, store_root = root}
	corrupt := [?]string {
		"DELETE FROM cursors",
		"UPDATE cursors SET tok='p3'", // the next page is already consumed
		"UPDATE cursors SET tok=''",
		"UPDATE cursors SET tok=char(10)",
		"INSERT INTO cursors(key,tok) SELECT key,'p9' FROM heads",
	}
	for sql in corrupt {
		if !testing.expect(t, exec(&s, restore), "restore") {return}
		if !testing.expect(t, exec(&s, sql), sql) {return}
		c, found, lst := store_load(&s, key, context.allocator)
		testing.expectf(t, found && lst == .Ok && !history_sound(&c), "%s: %v", sql, lst)
		collection_destroy(&c)
		host_run(t, &env, "resume", "x", .Storage)
		testing.expect_value(t, env.requests, 0)
		_, absent := usage_read(&s, key)
		testing.expectf(t, absent == .Storage, "%s made a budget row", sql)
	}
	if !testing.expect(t, exec(&s, restore), "restore") {return}
	{
		c, found, lst := store_load(&s, key, context.allocator)
		defer collection_destroy(&c)
		if !headed(t, found, lst) {return}
		testing.expect(t, history_sound(&c))
		testing.expect_value(t, commit_only(&c, nil, "p2", nil), Status.Cycle)
	}
	if !stage_commit(t, &s, key, {item_of("C", "t1")}, "", nil) {return}
	done, found, lst := store_load(&s, key, context.allocator)
	defer collection_destroy(&done)
	if !headed(t, found, lst) {return}
	testing.expect(t, done.done && history_sound(&done))
}

// A page is written only over the continuation that it was read from, and never
// over a finished head.
@(private)
check_moved_continuation :: proc(t: ^testing.T) {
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
	staged, ok := stage(t, &s, key, rows[:], "p3", nil)
	if !ok {return}
	defer collection_destroy(&staged.coll)
	for moved in ([]string{"UPDATE heads SET cursor='q2'", "UPDATE heads SET cursor='p2',done=1"}) {
		if !testing.expect(t, exec(&s, moved), moved) {return}
		head := raw_head(t, &s)
		wrote, uncertain := store_commit_page(&s, key, staged.before, staged.page, &staged.coll)
		if !committed(t, wrote, uncertain, .Stale) {return}
		testing.expect_value(t, raw_head(t, &s), head)
	}
	if !testing.expect(t, exec(&s, "UPDATE heads SET done=0"), "restore") {return}
	// Nothing of the refused pages was kept, and the page lands once.
	expect_state(t, &s, key, 1, 1, 0, 0, "p2")
	wrote, uncertain := store_commit_page(&s, key, staged.before, staged.page, &staged.coll)
	if !committed(t, wrote, uncertain, .Ok) {return}
	expect_state(t, &s, key, 2, 2, 0, 1, "p3")
}
