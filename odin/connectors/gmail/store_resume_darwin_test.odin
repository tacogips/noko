#+test
#+build darwin
package gmail

// What a stored head, history or continuation must be before a resume or a
// write builds on it. The tests in store_darwin_test.odin call these.

import "core:fmt"
import "core:strings"
import "core:testing"

// A digest that fails to render or to be kept is reported before any comparison.
@(private)
check_kept_digests :: proc(t: ^testing.T) {
	c := collection_make(context.allocator)
	defer collection_destroy(&c)
	first_rows, built := items("A")
	if !testing.expect(t, built, "there are no items") {return}
	if !testing.expect_value(t, page_commit(&c, Page{items = first_rows}, .Granted, false), Status.Ok) {return}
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
@(private = "file")
RAW_HEAD :: "SELECT quote(gen)||'|'||quote(cursor)||'|'||quote(done)||'|'||quote(calls) FROM heads"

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
		expect_refused_load(t, &s, &env, key, fields)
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

// Nothing is loaded, rendered, sent or budgeted.
@(private = "file")
expect_refused_load :: proc(t: ^testing.T, s: ^Store, env: ^Env, key, name: string) {
	c, found, lst := store_load(s, key, context.allocator)
	testing.expectf(t, !found && lst == .Storage && len(c.rows) == 0 && len(c.attachments) == 0 && len(c.cursors) == 0, "%s gave %v", name, lst)
	collection_destroy(&c)
	req, _, keyed := scenario(t, "digest", "x")
	if !keyed {return}
	out := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&out)
	testing.expectf(t, run_digest(env, req, &out) == .Storage && strings.builder_len(out) == 0, "%s was rendered", name)
	host_run(t, env, "resume", "x", .Storage)
	testing.expect_value(t, env.requests, 0)
	testing.expect_value(t, env.bytes, 0)
	no_budget(s, key, t, report_to_test)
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
		if !no_budget(&s, key, t, report_to_test) {return}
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
		head, held := kept_record(&s, RAW_HEAD, context.temp_allocator, t, report_to_test)
		if !held {return}
		wrote, uncertain := store_commit_page(&s, key, staged.before, staged.page, &staged.coll)
		if !committed(t, wrote, uncertain, .Stale) {return}
		after, kept := kept_record(&s, RAW_HEAD, context.temp_allocator, t, report_to_test)
		if !kept {return}
		testing.expect_value(t, after, head)
	}
	if !testing.expect(t, exec(&s, "UPDATE heads SET done=0"), "restore") {return}
	// Nothing of the refused pages was kept, and the page lands once.
	expect_state(t, &s, key, 1, 1, 0, 0, "p2")
	wrote, uncertain := store_commit_page(&s, key, staged.before, staged.page, &staged.coll)
	if !committed(t, wrote, uncertain, .Ok) {return}
	expect_state(t, &s, key, 2, 2, 0, 1, "p3")
}

// A head at generation 1 with the row A and p2 next, and the host that resumes
// it. lifetime: env borrows ctx and grants, which live as long as the value.
@(private = "file")
Seeded :: struct {
	root:   string,
	key:    string,
	store:  Store,
	grants: [4]Grant,
	ctx:    Context,
	env:    Env,
}

// False after a report. The caller defers unseed in either case.
@(private = "file")
seed :: proc(t: ^testing.T, h: ^Seeded) -> bool {
	h.root = make_root(t)
	h.grants = host_grants()
	h.ctx = Context{principal = "p1", grants = h.grants[:], now = HOST_NOW}
	h.env = Env{ctx = &h.ctx, store_root = h.root}
	keyed: bool
	h.key, keyed = test_key(t)
	if !keyed {return false}
	st: Status
	h.store, st = store_open(db_path(h.root), true)
	if !testing.expect_value(t, st, Status.Ok) {return false}
	if !testing.expect_value(t, store_create(&h.store, h.key), Status.Ok) {return false}
	return stage_commit(t, &h.store, h.key, {item_of("A", "t1")}, "p2", nil)
}

@(private = "file")
unseed :: proc(h: ^Seeded) {
	store_close(&h.store)
	drop_root(h.root)
}

// The collection that loads now. False, after a report, when it does not.
@(private = "file")
loads :: proc(t: ^testing.T, h: ^Seeded, rows, atts: int, name: string, loc := #caller_location) -> bool {
	c, found, st := store_load(&h.store, h.key, context.allocator)
	defer collection_destroy(&c)
	return testing.expectf(t, found && st == .Ok && len(c.rows) == rows && len(c.attachments) == atts,
		"%s: %v with %d rows and %d attachments", name, st, len(c.rows), len(c.attachments), loc = loc)
}

// A stored row that no commit could have written is Storage, and the bounds
// themselves load.
@(private)
check_corrupt_rows :: proc(t: ^testing.T) {
	h: Seeded
	defer unseed(&h)
	if !seed(t, &h) {return}
	RESTORE :: "UPDATE heads SET gen=1,cursor='p2'; DELETE FROM rows; INSERT INTO rows(key,id,thread,snippet) SELECT key,'A','t1','' FROM heads"
	// 999 rows more, so that there are as many as a collection may reference.
	FILL :: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<999) INSERT INTO rows(key,id,thread,snippet) SELECT key,'r'||i,'t1','' FROM n,heads"
	bad := [?]string {
		// The same id twice after decoding.
		"INSERT INTO rows(key,id,thread,snippet) SELECT key,x'41','t1','' FROM heads",
		"UPDATE rows SET id='a/b'",
		"UPDATE rows SET thread='t 1'",
		"UPDATE rows SET thread=''",
		"UPDATE rows SET thread=x'7431'",
		"UPDATE rows SET snippet=CAST(x'ff' AS TEXT)",
		"UPDATE rows SET snippet=x'61'",
		// 65538 bytes.
		"UPDATE rows SET snippet=replace(hex(zeroblob(32769)),'0','x')",
		FILL + "; INSERT INTO rows(key,id,thread,snippet) SELECT key,'s','t1','' FROM heads",
		// No page has been committed, so there is no row.
		"UPDATE heads SET gen=0,cursor=''",
	}
	for sql in bad {
		if !testing.expect(t, exec(&h.store, RESTORE), "restore") {return}
		if !testing.expect(t, exec(&h.store, sql), sql) {return}
		expect_refused_load(t, &h.store, &h.env, h.key, sql)
	}
	good := [?]struct {
		sql:     string,
		rows:    int,
		snippet: int,
	} {
		{"UPDATE rows SET snippet=''", 1, 0},
		{"UPDATE rows SET snippet=replace(hex(zeroblob(30000)),'0','x')", 1, 60_000},
		{"UPDATE rows SET snippet=replace(hex(zeroblob(32768)),'0','x')", 1, MAX_METADATA},
		{FILL, MAX_REFS, 0},
	}
	for row in good {
		if !testing.expect(t, exec(&h.store, RESTORE), "restore") {return}
		if !testing.expect(t, exec(&h.store, row.sql), row.sql) {return}
		c, found, st := store_load(&h.store, h.key, context.allocator)
		defer collection_destroy(&c)
		if !headed(t, found, st) || !testing.expect_value(t, len(c.rows), row.rows) {return}
		// A sorts before every r.
		testing.expect_value(t, len(c.rows[0].snippet), row.snippet)
	}
}

// An attachment needs its row, one place in the order and fields no longer than
// the projection writes. The committed pages bound their number.
@(private)
check_corrupt_attachments :: proc(t: ^testing.T) {
	h: Seeded
	defer unseed(&h)
	if !seed(t, &h) {return}
	ONE :: "INSERT INTO attachments(key,message,att,part,filename,mime,size,status,category,summary) SELECT key,'A','k','1','f','text/plain',3,'extracted','report','s' FROM heads"
	RESTORE :: "UPDATE heads SET gen=1; DELETE FROM attachments; " + ONE
	MORE :: "INSERT INTO attachments(key,message,att,part,filename,mime,size,status,category,summary) SELECT key,'A','m'||i,'1','f','text/plain',3,'extracted','','' FROM n,heads"
	// With the one of RESTORE, as many as one page may hold, and one more.
	FULL :: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<1999) " + MORE
	OVER :: "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<2000) " + MORE
	bad := [?]string {
		"UPDATE attachments SET message='Z'",
		"UPDATE attachments SET message='0'",
		// The same pair twice after decoding.
		"INSERT INTO attachments(key,message,att,part,filename,mime,size,status,category,summary) SELECT key,'A',x'6b','1','f','text/plain',3,'extracted','','' FROM heads",
		"UPDATE attachments SET message=x'41'",
		"UPDATE attachments SET att=''",
		"UPDATE attachments SET att=replace(hex(zeroblob(1025)),'0','k')",
		"UPDATE attachments SET part=replace(hex(zeroblob(17)),'0','1')",
		"UPDATE attachments SET filename=replace(hex(zeroblob(128)),'0','f')",
		"UPDATE attachments SET filename=CAST(x'ff' AS TEXT)",
		"UPDATE attachments SET mime=replace(hex(zeroblob(64)),'0','m')",
		"UPDATE attachments SET category=replace(hex(zeroblob(17)),'0','c')",
		"UPDATE attachments SET summary=replace(hex(zeroblob(4001)),'0','s')",
		// One scalar more than the projection writes, far below the byte bound.
		"UPDATE attachments SET summary=replace(hex(zeroblob(1000)),'0','s')||'s'",
		"UPDATE attachments SET summary=x'73'",
		OVER,
		"UPDATE heads SET gen=0,cursor=''; DELETE FROM rows",
	}
	for sql in bad {
		if !testing.expect(t, exec(&h.store, RESTORE), "restore") {return}
		if !testing.expect(t, exec(&h.store, sql), sql) {return}
		expect_refused_load(t, &h.store, &h.env, h.key, sql)
		// The last case takes the row away too.
		if !testing.expect(t, exec(&h.store, "INSERT OR IGNORE INTO rows(key,id,thread,snippet) SELECT key,'A','t-A','' FROM heads; UPDATE heads SET gen=1,cursor='p2'"), "restore") {return}
	}
	good := [?]struct {
		sql:     string,
		atts:    int,
		summary: int, // bytes of the first summary that must survive, or 0
	} {
		// The root part of a mail that is one file, and a key made from a part id.
		{"UPDATE attachments SET part='',att='p.'", 1, 0},
		{"UPDATE attachments SET att='p.1'", 1, 0},
		{"UPDATE attachments SET size=0", 1, 0},
		{"UPDATE attachments SET size=2147483647", 1, 0},
		// The most scalars, of four bytes each.
		{"UPDATE attachments SET att=replace(hex(zeroblob(1024)),'0','k'),filename=replace(hex(zeroblob(127)),'0','f')||'f',mime=replace(hex(zeroblob(63)),'0','m')||'m',summary=replace(hex(zeroblob(1000)),'0',char(128512))", 1, 8000},
		{FULL, MAX_PAGE_ATTACHMENTS, 0},
		// A second page allows as many again.
		{OVER + "; UPDATE heads SET gen=2", MAX_PAGE_ATTACHMENTS + 1, 0},
	}
	for row in good {
		if !testing.expect(t, exec(&h.store, RESTORE), "restore") {return}
		if !testing.expect(t, exec(&h.store, row.sql), row.sql) {return}
		if !loads(t, &h, 1, row.atts, row.sql) {return}
		if row.summary > 0 {
			c, found, st := store_load(&h.store, h.key, context.allocator)
			defer collection_destroy(&c)
			if !headed(t, found, st) || !testing.expect_value(t, len(c.attachments), 1) {return}
			testing.expect_value(t, len(c.attachments[0].summary), row.summary)
		}
	}
	// Two keys of one part keep the order of storage in the digest.
	if !testing.expect(t, exec(&h.store, RESTORE + "; INSERT INTO attachments(key,message,att,part,filename,mime,size,status,category,summary) SELECT key,'A','j','1','first','text/plain',3,'extracted','','' FROM heads"), "ties") {return}
	c, found, st := store_load(&h.store, h.key, context.allocator)
	defer collection_destroy(&c)
	if !headed(t, found, st) || !testing.expect_value(t, len(c.attachments), 2) {return}
	text, ok := digest(&c, context.temp_allocator)
	testing.expect(t, ok && strings.index(text, `"attachmentId":"j"`) >= 0 && strings.index(text, `"attachmentId":"j"`) < strings.index(text, `"attachmentId":"k"`))
}

// History and generation are bounded before anything of them is copied.
@(private)
check_history_bounds :: proc(t: ^testing.T) {
	h: Seeded
	defer unseed(&h)
	if !seed(t, &h) {return}
	// 99 consumed cursors, as many as 100 pages leave.
	HISTORY :: "DELETE FROM cursors; WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<99) INSERT INTO cursors(key,tok) SELECT key,printf('c%03d',i) FROM n,heads"
	RESTORE :: "UPDATE heads SET gen=100,cursor='live',done=0; " + HISTORY
	// The lengths are of no other copy of a load, so a refused request of one
	// of them would show that the text was copied.
	LONG :: "replace(hex(zeroblob(2049)),'0','x')"
	bad := [?]struct {
		sql:    string,
		copied: int, // bytes that no load may ask for
	} {
		{"UPDATE heads SET gen=101", 0},
		{"INSERT INTO cursors(key,tok) SELECT key,replace(hex(zeroblob(38)),'0','z')||'z' FROM heads", 77},
		{"UPDATE heads SET cursor=" + LONG, 4098},
		{"UPDATE cursors SET tok=" + LONG + " WHERE tok='c099'", 4098},
	}
	for row in bad {
		if !testing.expect(t, exec(&h.store, RESTORE), "restore") {return}
		if !testing.expect(t, exec(&h.store, row.sql), row.sql) {return}
		watch := Flaky{backing = context.allocator, only = row.copied}
		c, found, st := store_load(&h.store, h.key, flaky_allocator(&watch))
		testing.expectf(t, !found && st == .Storage && watch.refused == 0, "%s: %v, copied %d bytes", row.sql, st, watch.refused)
		collection_destroy(&c)
		expect_refused_load(t, &h.store, &h.env, h.key, row.sql)
	}
	// The longest cursor that may be sent still loads.
	if !testing.expect(t, exec(&h.store, RESTORE + "; UPDATE heads SET cursor=replace(hex(zeroblob(2048)),'0','x')"), "longest") {return}
	if !loads(t, &h, 1, 0, "longest cursor") {return}
	// At the last generation a collection with a next page is at its limit, and
	// a finished one is complete.
	if !testing.expect(t, exec(&h.store, RESTORE), "restore") {return}
	host_run(t, &h.env, "resume", "x", .Limit)
	if !testing.expect(t, exec(&h.store, "UPDATE heads SET cursor='',done=1"), "finish") {return}
	host_run(t, &h.env, "resume", "x", .Ok, `"pages":0,"messages":1,"complete":true`)
	testing.expect_value(t, h.env.requests, 0)
}

// A call count that the signed column cannot take is never written.
@(private)
check_call_ceiling :: proc(t: ^testing.T) {
	h: Seeded
	defer unseed(&h)
	if !seed(t, &h) {return}
	if !testing.expect(t, exec(&h.store, "UPDATE heads SET calls=9223372036854775807"), "maximum") {return}
	host_run(t, &h.env, "resume", "x", .Storage)
	testing.expect_value(t, h.env.requests, 0)
	if !no_budget(&h.store, h.key, t, report_to_test) {return}
	// Without a grant the answer is the refusal of authority, as before.
	h.ctx.grants = nil
	host_run(t, &h.env, "resume", "x", .Denied)
	h.ctx.grants = h.grants[:]

	full := Collection{calls = u64(max(i64))}
	testing.expect_value(t, page_admit(&full, .Granted, false), Status.Storage)
	testing.expect_value(t, page_admit(&full, .Denied, false), Status.Denied)
	testing.expect_value(t, page_admit(&full, .Granted, true), Status.Cancelled)
	testing.expect_value(t, full.calls, u64(max(i64)))

	// A count past the column leaves head and rows as they were.
	rows := [?]Item{item_of("B", "t1")}
	staged, ok := stage(t, &h.store, h.key, rows[:], "p3", nil)
	if !ok {return}
	defer collection_destroy(&staged.coll)
	staged.coll.calls = u64(max(i64)) + 1
	head, held := kept_record(&h.store, RAW_HEAD, context.temp_allocator, t, report_to_test)
	if !held {return}
	wrote, uncertain := store_commit_page(&h.store, h.key, staged.before, staged.page, &staged.coll)
	if !committed(t, wrote, uncertain, .Storage) {return}
	after, kept := kept_record(&h.store, RAW_HEAD, context.temp_allocator, t, report_to_test)
	if !kept {return}
	testing.expect_value(t, after, head)
	expect_state(t, &h.store, h.key, 1, 1, 0, 0, "p2")

	// The last count that can be admitted is written and read again.
	if !testing.expect(t, exec(&h.store, "UPDATE heads SET calls=9223372036854775806"), "one below") {return}
	c, cok := loaded(t, &h.store, h.key)
	defer collection_destroy(&c)
	if !cok {return}
	if !published(t, &h.store, h.key, &c, {"B"}, "") {return}
	// A later process reads it from the file, through a new read-only handle.
	store_close(&h.store)
	reopened: Status
	h.store, reopened = store_open(db_path(h.root), false)
	if !testing.expect_value(t, reopened, Status.Ok) {return}
	last, lok := loaded(t, &h.store, h.key)
	defer collection_destroy(&last)
	if !lok {return}
	testing.expect_value(t, last.calls, u64(max(i64)))
	testing.expect(t, last.done)
	testing.expect_value(t, last.cursor, "")
}

// Only a probe that counts no row is an absence.
@(private)
check_absence_probe :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	ROW :: "DELETE FROM budgets; INSERT INTO budgets(key,requests,bytes,refs,epoch,pend_requests,pend_bytes) VALUES"
	cases := [?]struct {
		sql:    string,
		absent: bool,
	} {
		{"DELETE FROM budgets", true},
		{ROW + "('other',0,0,0,0,0,0)", true},
		{ROW + "('k',0,0,0,0,0,0)", false},
		{ROW + "('k','x',0,0,0,0,0)", false},
		{"DROP TABLE budgets", false},
	}
	for row in cases {
		if !testing.expect(t, exec(&s, row.sql), row.sql) {return}
		reports := 0
		absent := no_budget(&s, "k", &reports, count_report)
		testing.expectf(t, absent == row.absent && reports == (row.absent ? 0 : 1), "%s: %v after %d reports", row.sql, absent, reports)
	}
}

// A record that was not read or kept is reported before any comparison, so two
// lost copies never pass for an unchanged record.
@(private)
check_record_copies :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	s, st := store_open(db_path(root), true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	QUERY :: "SELECT quote(address) FROM mailboxes"
	if !testing.expect(t, exec(&s, "INSERT INTO mailboxes(account,address) VALUES('a','one')"), "seed") {return}
	// Whether the record reads the same before and after change. compared says
	// that both copies were there to be compared.
	unchanged :: proc(s: ^Store, change: string, first, second: ^Flaky, reports: ^int) -> (same, compared: bool) {
		before, held := kept_record(s, QUERY, flaky_allocator(first), reports, count_report)
		if !held {return}
		defer delete(before, flaky_allocator(first))
		if change != "" && !exec(s, change) {return}
		after, kept := kept_record(s, QUERY, flaky_allocator(second), reports, count_report)
		if !kept {return}
		defer delete(after, flaky_allocator(second))
		return after == before, true
	}
	for row in ([]struct {a, b: bool, reads: int}{{true, false, 0}, {false, true, 1}, {true, true, 0}}) {
		first := Flaky{backing = context.allocator, fail_at = 1 if row.a else 0}
		second := Flaky{backing = context.allocator, fail_at = 1 if row.b else 0}
		reports := 0
		_, compared := unchanged(&s, "", &first, &second, &reports)
		testing.expectf(t, !compared && reports == 1 && second.calls == row.reads, "%v %v: %d reports", row.a, row.b, reports)
	}
	for row in ([]struct {change: string, same: bool}{{"", true}, {"UPDATE mailboxes SET address='two'", false}}) {
		first := Flaky{backing = context.allocator}
		second := Flaky{backing = context.allocator}
		reports := 0
		same, compared := unchanged(&s, row.change, &first, &second, &reports)
		testing.expectf(t, compared && same == row.same && reports == 0 && first.calls == 1 && second.calls == 1, "%q: %v", row.change, same)
	}
}
