#+test
#+build darwin
package gmail

import "core:fmt"
import "core:strings"
import "core:sys/posix"
import "core:testing"
import registry "../registry"
import transport "../transport"

// A private directory under the isolated TMPDIR of the test run. Callers join
// paths onto it and remove them, so the test stops here unless it is confirmed.
@(private)
make_root ::proc(t: ^testing.T) -> string {
	base := posix.getenv("TMPDIR")
	if base == nil || len(string(base)) == 0 {testing.fail_now(t, "TMPDIR is not set")}
	pattern, perr := strings.concatenate({string(base), "/gmail-store.XXXXXX"}, context.temp_allocator)
	buf: [512]u8
	if perr != nil || len(pattern) == 0 || len(pattern) >= len(buf) {testing.fail_now(t, "the private test directory has no usable name")}
	n := copy(buf[:], pattern)
	if posix.mkdtemp(raw_data(buf[:])) == nil {testing.fail_now(t, "cannot create the private test directory")}
	root, cerr := strings.clone(string(buf[:n]), context.temp_allocator)
	if cerr != nil || len(root) != n {testing.fail_now(t, "cannot keep the name of the private test directory")}
	return root
}

@(private)
drop_root ::proc(root: string) {
	// An empty root would name files at the top of the file system.
	if len(root) == 0 {return}
	for name in ([]string{"gmail.db", "gmail.db-journal"}) {
		path, perr := strings.concatenate({root, "/", name}, context.temp_allocator)
		if perr != nil {continue}
		cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
		if cerr == nil {posix.unlink(cpath)}
	}
	croot, rerr := strings.clone_to_cstring(root, context.temp_allocator)
	if rerr == nil {posix.rmdir(croot)}
}

// Commits one page as a run does. uncertain says that the store may hold it,
// so the handle may not be used again before a reconciliation.
@(private)
publish ::proc(s: ^Store, key: string, c: ^Collection, ids: []string, next: string) -> (st: Status, uncertain: bool) {
	before := c.gen
	pg := Page{gen = c.gen, cursor = strings.clone(c.cursor, context.temp_allocator), items = items(..ids), next = next}
	if st = page_admit(c, .Granted, false); st != .Ok {return}
	if st = page_commit(c, pg, .Granted, false); st != .Ok {return}
	return store_commit_page(s, key, before, pg, c)
}

// Whether a scenario may go on with its handle.
@(private)
may_continue :: proc(st: Status, uncertain: bool, want: Status) -> bool {
	return !uncertain && st == want
}

// publish with the expected status. A scenario stops on false.
@(private)
published :: proc(t: ^testing.T, s: ^Store, key: string, c: ^Collection, ids: []string, next: string, want := Status.Ok, loc := #caller_location) -> bool {
	st, uncertain := publish(s, key, c, ids, next)
	testing.expect_value(t, st, want, loc = loc)
	testing.expect(t, !uncertain, "the outcome of the commit is unknown", loc = loc)
	return may_continue(st, uncertain, want)
}

// Refuses the first temporary request of size bytes and no other.
@(private = "file")
refusing :: proc(size: int) -> Flaky {
	return Flaky{backing = context.temp_allocator, only = size}
}

// A copy of SQL or of a path that has no memory never reads as success. Faults
// hit context.temp_allocator only, around one production call, and the size
// picks the copy, so no count of earlier allocations matters.
@(private = "file")
check_refused_copies :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)

	// The injector does refuse the copy of a COMMIT, once.
	control := refusing(len("COMMIT") + 1)
	{
		context.temp_allocator = flaky_allocator(&control)
		_, first := strings.clone_to_cstring("COMMIT", context.temp_allocator)
		_, second := strings.clone_to_cstring("COMMIT", context.temp_allocator)
		testing.expect(t, first != nil && second == nil)
	}

	// Without the name of the database nothing is opened or created.
	unnamed := refusing(len(path) + 1)
	ost: Status
	{
		context.temp_allocator = flaky_allocator(&unnamed)
		lost: Store
		lost, ost = store_open(path, true)
		store_close(&lost)
	}
	testing.expect_value(t, unnamed.refused, len(path) + 1)
	testing.expect_value(t, ost, Status.Storage)
	info: posix.stat_t
	testing.expect(t, posix.lstat(strings.clone_to_cstring(path, context.temp_allocator), &info) != .OK)

	writer, wst := store_open(path, true)
	testing.expect_value(t, wst, Status.Ok)
	defer store_close(&writer)
	testing.expect_value(t, store_create(&writer, key), Status.Ok)
	seed, found, sst := store_load(&writer, key, context.allocator)
	testing.expect(t, found && sst == .Ok)
	defer collection_destroy(&seed)
	if !published(t, &writer, key, &seed, {"A"}, "p2") {return}

	// A load ends its transaction: the same handle can begin another one.
	reading := refusing(len("COMMIT") + 1)
	held: Collection
	there: bool
	lst: Status
	{
		context.temp_allocator = flaky_allocator(&reading)
		held, there, lst = store_load(&writer, key, context.allocator)
	}
	defer collection_destroy(&held)
	testing.expect(t, there && lst == .Ok)
	testing.expect(t, exec(&writer, "BEGIN IMMEDIATE"), "the load left its transaction open")
	testing.expect(t, exec(&writer, "ROLLBACK"))

	// A page that is reported as written is durable for another handle.
	before := held.gen
	pg := Page{gen = held.gen, cursor = strings.clone(held.cursor, context.temp_allocator), items = items("B")}
	testing.expect_value(t, page_commit(&held, pg, .Granted, false), Status.Ok)
	writing := refusing(len("COMMIT") + 1)
	wrote: Status
	uncertain: bool
	{
		context.temp_allocator = flaky_allocator(&writing)
		wrote, uncertain = store_commit_page(&writer, key, before, pg, &held)
	}
	testing.expect_value(t, wrote, Status.Ok)
	testing.expect(t, !uncertain)

	// Built SQL whose copy is refused fails and runs nothing.
	sql := "INSERT INTO mailboxes(account,address) VALUES('a','b')"
	for prepared in ([]bool{false, true}) {
		dynamic_sql := refusing(len(sql) + 1)
		ran: bool
		{
			context.temp_allocator = flaky_allocator(&dynamic_sql)
			if prepared {
				st: Stmt
				st, ran = prepare(&writer, sql)
				sqlite3_finalize(st.h)
			} else {
				ran = exec(&writer, sql)
			}
		}
		testing.expect_value(t, dynamic_sql.refused, len(sql) + 1)
		testing.expect(t, !ran)
	}
	_, empty := prepare(&writer, "-- no statement")
	testing.expect(t, !empty, "a statement without a handle")

	store_close(&writer)
	fresh, fst := store_open(path, false)
	testing.expect_value(t, fst, Status.Ok)
	defer store_close(&fresh)
	landed, again, ast := store_load(&fresh, key, context.allocator)
	testing.expect(t, again && ast == .Ok)
	defer collection_destroy(&landed)
	testing.expect_value(t, landed.gen, before + 1)
	testing.expect(t, landed.done)
	testing.expect_value(t, landed.cursor, "")
	testing.expect_value(t, len(landed.rows), 2)
	if len(landed.rows) == 2 {
		testing.expect_value(t, landed.rows[1].id, "B")
	}
	testing.expect_value(t, len(landed.cursors), 1)
	if len(landed.cursors) == 1 {
		testing.expect_value(t, landed.cursors[0], "p2")
	}
	absent, aok := prepare(&fresh, "SELECT account FROM mailboxes")
	testing.expect(t, aok && sqlite3_step(absent.h) == SQLITE_DONE, "the refused SQL ran")
	sqlite3_finalize(absent.h)
}

// The answer of digest may be MAX_OUTPUT bytes, the envelope counted, and not
// one more. Snippets with quotes and line breaks grow when they are written.
@(private = "file")
check_digest_cap :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	ctx := Context{principal = "p1"}
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)

	// 17 messages of 60000 bytes and a last one that takes up the rest.
	ROWS :: 18
	plain := strings.repeat("x", 59_996, context.temp_allocator)
	snippet := strings.concatenate({`"\`, "\n\t", plain}, context.temp_allocator)
	page :: proc(snippet, last: string) -> []Item {
		rows := make([]Item, ROWS, context.temp_allocator)
		for i in 0 ..< ROWS {rows[i] = Item{fmt.tprintf("m%02d", i), "t1", snippet if i < ROWS - 1 else last}}
		return rows
	}
	room := MAX_OUTPUT - len(`{"ok":true,"data":`) - len("}")
	probe := collection_make(context.allocator)
	defer collection_destroy(&probe)
	testing.expect_value(t, page_commit(&probe, Page{items = page(snippet, "")}, .Granted, false), Status.Ok)
	bare, made := digest(&probe, context.allocator)
	defer delete(bare)
	testing.expect(t, made)
	// Each further byte of the last snippet is one byte of output.
	pad := room - len(bare)
	if !testing.expectf(t, pad > 0 && pad < 60_000, "pad %d", pad) {return}

	// In the last row the items end exactly at the bound, two bytes past atcap
	// with its closing brackets, and one of them has an attachment.
	tail := [1]Attachment{att_of("m00", "k", "1")}
	for row in ([]struct {
		q:     string,
		extra: int,
		atts:  []Attachment,
		want:  Status,
	}{{"atcap", 0, nil, .Ok}, {"over", 1, nil, .Limit}, {"tail", 2, tail[:], .Limit}}) {
		req, pst := parse({"digest", "--account", "acct1", "--q", row.q})
		testing.expect_value(t, pst, Status.Ok)
		key := collection_key("p1", req, context.temp_allocator)
		testing.expect_value(t, store_create(&s, key), Status.Ok)
		c, found, lst := store_load(&s, key, context.allocator)
		testing.expect(t, found && lst == .Ok)
		defer collection_destroy(&c)
		last := strings.repeat("x", pad + row.extra, context.temp_allocator)
		pg := Page{items = page(snippet, last), attachments = row.atts}
		testing.expect_value(t, page_commit(&c, pg, .Granted, false), Status.Ok)
		wrote, uncertain := store_commit_page(&s, key, 0, pg, &c)
		testing.expect(t, wrote == .Ok && !uncertain)
		if !may_continue(wrote, uncertain, .Ok) {return}

		env := Env{ctx = &ctx, store_root = root}
		out := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out)
		strings.write_string(&out, "kept|")
		rendered = 0
		testing.expect_value(t, run_digest(&env, req, &out), row.want)
		// No attachment is rendered when its list cannot follow the items.
		if row.atts != nil {testing.expect_value(t, rendered, ROWS)}
		testing.expect_value(t, env.requests, 0)
		got := strings.to_string(out)
		if row.want == .Ok {
			testing.expect_value(t, len(got), len("kept|") + MAX_OUTPUT)
			testing.expect(t, strings.has_suffix(got, "]}}"))
		} else {
			testing.expect_value(t, got, "kept|")
		}
	}
}

// A digest says "not collected" only for a folder, file or key that is not
// there; a store that cannot be opened is a storage failure. Nothing is made.
@(private = "file")
check_digest_absence :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	cpath := strings.clone_to_cstring(path, context.temp_allocator)
	collected, _ := parse({"digest", "--account", "acct1", "--q", "x"})
	other, _ := parse({"digest", "--account", "acct1", "--q", "y"})
	ctx := Context{principal = "p1"}

	run :: proc(t: ^testing.T, ctx: ^Context, folder: string, req: Request, want: Status, reason: Reason, output := "", loc := #caller_location) {
		env := Env{ctx = ctx, store_root = folder}
		out := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out)
		testing.expect_value(t, run_digest(&env, req, &out), want, loc = loc)
		testing.expect_value(t, env.reason, reason, loc = loc)
		testing.expect_value(t, env.requests, 0, loc = loc)
		testing.expect_value(t, strings.to_string(out), output, loc = loc)
	}
	info: posix.stat_t
	nowhere := fmt.tprintf("%s/none", root)
	run(t, &ctx, nowhere, collected, .Invalid, .Not_Collected)
	testing.expect(t, posix.lstat(strings.clone_to_cstring(nowhere, context.temp_allocator), &info) != .OK)
	run(t, &ctx, root, collected, .Invalid, .Not_Collected)
	testing.expect(t, posix.lstat(cpath, &info) != .OK)

	testing.expect(t, posix.mkdir(cpath, transmute(posix.mode_t)u16(0o700)) == .OK)
	run(t, &ctx, root, collected, .Storage, .None)
	testing.expect(t, posix.rmdir(cpath) == .OK)

	// Without the path of the database there is no answer about it.
	short := refusing(len(path))
	{
		context.temp_allocator = flaky_allocator(&short)
		run(t, &ctx, root, collected, .Storage, .None)
	}
	testing.expect_value(t, short.refused, len(path))

	want: string
	{
		s, st := store_open(path, true)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		key := collection_key("p1", collected, context.temp_allocator)
		testing.expect_value(t, store_create(&s, key), Status.Ok)
		c, found, lst := store_load(&s, key, context.allocator)
		testing.expect(t, found && lst == .Ok)
		defer collection_destroy(&c)
		if !published(t, &s, key, &c, {"A"}, "") {return}
		want = strings.concatenate({`{"ok":true,"data":`, digest(&c, context.temp_allocator), "}"}, context.temp_allocator)
	}
	run(t, &ctx, root, other, .Invalid, .Not_Collected)
	run(t, &ctx, root, collected, .Ok, .None, want)
}

// A COMMIT that a reader blocks is uncertain. It is never a success, and the
// reopened store decides what landed before any further page.
@(private = "file")
check_uncertain_commit :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)
	writer, wst := store_open(path, true)
	testing.expect_value(t, wst, Status.Ok)
	defer store_close(&writer)
	testing.expect_value(t, store_create(&writer, key), Status.Ok)
	c, found, lst := store_load(&writer, key, context.allocator)
	testing.expect(t, found && lst == .Ok)
	defer collection_destroy(&c)

	reader, rst := store_open(path, false)
	testing.expect_value(t, rst, Status.Ok)
	defer store_close(&reader)
	testing.expect(t, exec(&reader, "BEGIN; SELECT count(*) FROM heads"))
	before := c.gen
	// One attempt. The scenarios stop here, and so nothing else uses writer.
	wrote, uncertain := publish(&writer, key, &c, {"A"}, "p2")
	testing.expect_value(t, wrote, Status.Storage)
	testing.expect(t, uncertain)
	testing.expect(t, !may_continue(wrote, uncertain, .Ok))
	testing.expect(t, exec(&reader, "ROLLBACK"))

	store_close(&writer)
	fresh, fst := store_open(path, true)
	testing.expect_value(t, fst, Status.Ok)
	writer = fresh
	// Nothing landed: the head is where it was and the page is not there.
	testing.expect_value(t, store_reconcile(&writer, key, before, &c), Status.Storage)
	durable, there, dst := store_load(&writer, key, context.allocator)
	testing.expect(t, there && dst == .Ok)
	defer collection_destroy(&durable)
	testing.expect_value(t, durable.gen, before)
	testing.expect_value(t, len(durable.rows), 0)
}

// A page of count messages and ten attachments each, both in reverse order.
@(private = "file")
reversed_page :: proc(count: int) -> Page {
	rows := make([]Item, count, context.temp_allocator)
	atts := make([]Attachment, 10 * count, context.temp_allocator)
	for i in 0 ..< count {rows[i] = item_of(fmt.tprintf("m%04d", count - 1 - i), "t1")}
	for i in 0 ..< len(atts) {
		n := len(atts) - 1 - i
		atts[i] = att_of(fmt.tprintf("m%04d", n / 10), fmt.tprintf("k%d", n % 10), "1")
	}
	return Page{items = rows, next = "p2", attachments = atts}
}

// The commit prepares each statement once and reads each attachment once,
// whatever the order and number of the page.
@(private = "file")
check_insert_work :: proc(t: ^testing.T) {
	for count in ([]int{50, 100}) {
		root := make_root(t)
		defer drop_root(root)
		path := fmt.tprintf("%s/gmail.db", root)
		req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
		key := collection_key("p1", req, context.temp_allocator)
		s, st := store_open(path, true)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		testing.expect_value(t, store_create(&s, key), Status.Ok)
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		pg := reversed_page(count)
		if !testing.expect_value(t, page_commit(&c, pg, .Granted, false), Status.Ok) {return}

		// The part of the last message fails after every other one was written.
		testing.expect(t, exec(&s, "CREATE TRIGGER late BEFORE INSERT ON attachments WHEN NEW.message='m0049' AND NEW.att='k9' BEGIN SELECT RAISE(ABORT,'injected'); END"))
		if count == 50 {
			failed, unsure := store_commit_page(&s, key, 0, pg, &c)
			testing.expect_value(t, failed, Status.Storage)
			testing.expect(t, !unsure)
			if !may_continue(failed, unsure, .Storage) {return}
			none, found, lst := store_load(&s, key, context.allocator)
			testing.expect(t, found && lst == .Ok && none.gen == 0 && len(none.rows) == 0 && len(none.attachments) == 0)
			collection_destroy(&none)
		}
		testing.expect(t, exec(&s, "DROP TRIGGER late"))

		statements_prepared, attachments_visited = 0, 0
		wrote, uncertain := store_commit_page(&s, key, 0, pg, &c)
		testing.expect_value(t, wrote, Status.Ok)
		if !may_continue(wrote, uncertain, .Ok) {return}
		// The head, the rows and the attachments; a first page has no cursor.
		testing.expect_value(t, statements_prepared, 3)
		testing.expect_value(t, attachments_visited, 10 * count)

		// An old message keeps its first projection, and a repeated new one is
		// written once.
		second := Page {
			gen = c.gen,
			cursor = "p2",
			items = {item_of("n1", "t1"), item_of("m0000", "t1"), item_of("n1", "t1")},
			attachments = {att_of("n1", "k", "1"), att_of("m0000", "zz", "1")},
		}
		if !testing.expect_value(t, page_commit(&c, second, .Granted, false), Status.Ok) {return}
		statements_prepared, attachments_visited = 0, 0
		wrote, uncertain = store_commit_page(&s, key, 1, second, &c)
		testing.expect_value(t, wrote, Status.Ok)
		if !may_continue(wrote, uncertain, .Ok) {return}
		testing.expect_value(t, statements_prepared, 4)
		testing.expect_value(t, attachments_visited, 2)

		// A writer behind the head prepares only the head.
		statements_prepared = 0
		late, unsure := store_commit_page(&s, key, 0, pg, &c)
		testing.expect_value(t, late, Status.Stale)
		testing.expect(t, !unsure)
		testing.expect_value(t, statements_prepared, 1)

		d, found, lst := store_load(&s, key, context.allocator)
		testing.expect(t, found && lst == .Ok)
		defer collection_destroy(&d)
		testing.expect(t, same_collection(&c, &d))
		testing.expect_value(t, len(d.rows), count + 1)
		testing.expect_value(t, len(d.attachments), 10 * count + 1)
	}
}

@(test)
store_commits_reload_and_dedup_across_restart :: proc(t: ^testing.T) {
	check_insert_work(t)
	check_uncertain_commit(t)
	check_refused_copies(t)
	check_digest_absence(t)
	check_digest_cap(t)
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)
	{
		s, st := store_open(path, true)
		testing.expect_value(t, st, Status.Ok)
		defer store_close(&s)
		testing.expect_value(t, store_create(&s, key), Status.Ok)
		testing.expect_value(t, store_create(&s, key), Status.Invalid)
		c, found, lst := store_load(&s, key, context.allocator)
		testing.expect(t, found)
		testing.expect_value(t, lst, Status.Ok)
		defer collection_destroy(&c)
		if !published(t, &s, key, &c, {"A", "B"}, "p2") {return}
	}
	// A fresh handle sees exactly the committed prefix and resumes from it.
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	c, found, lst := store_load(&s, key, context.allocator)
	testing.expect(t, found)
	testing.expect_value(t, lst, Status.Ok)
	defer collection_destroy(&c)
	testing.expect_value(t, c.gen, u64(1))
	testing.expect_value(t, c.cursor, "p2")
	testing.expect_value(t, len(c.rows), 2)
	if !published(t, &s, key, &c, {"B", "C"}, "") {return}
	d, dfound, dst := store_load(&s, key, context.allocator)
	testing.expect(t, dfound)
	testing.expect_value(t, dst, Status.Ok)
	defer collection_destroy(&d)
	testing.expect_value(t, len(d.rows), 3)
	testing.expect(t, d.done)
	testing.expect_value(t, d.gen, u64(2))
	testing.expect_value(t, len(d.cursors), 1)
}

@(test)
store_refuses_stale_generation_without_writing :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	// Two writers load the same head. The second commit must lose.
	first, _, _ := store_load(&s, key, context.allocator)
	defer collection_destroy(&first)
	second, _, _ := store_load(&s, key, context.allocator)
	defer collection_destroy(&second)
	if !published(t, &s, key, &first, {"A"}, "p2") {return}
	if !published(t, &s, key, &second, {"Z"}, "p9", want = .Stale) {return}
	c, found, _ := store_load(&s, key, context.allocator)
	testing.expect(t, found)
	defer collection_destroy(&c)
	testing.expect_value(t, len(c.rows), 1)
	testing.expect_value(t, c.rows[0].id, "A")
	testing.expect_value(t, c.cursor, "p2")
	testing.expect_value(t, c.gen, u64(1))
}

@(private = "file", thread_local)
family_lookups: int

@(private = "file")
tokenless: registry.Family = {id = "gmail", hosts = {"gmail.googleapis.com"}}

// A family is looked up once per command and side, however many requests follow.
// A missing family, or one that names no host for the token, sends nothing and
// is not remembered. The client was never opened, so nothing is dialed.
@(private = "file")
check_family_lookups :: proc(t: ^testing.T) {
	counting :: proc(id: string) -> (^registry.Family, bool) {
		family_lookups += 1
		return registry.find(id)
	}
	client: transport.Client
	env := Env{client = &client, find_family = counting}
	family_lookups = 0
	for _ in 0 ..< 5 {
		_, st := fetch(&env, API_PREFIX + "profile", 64, context.temp_allocator)
		testing.expect_value(t, st, Status.Transport)
	}
	testing.expect_value(t, env.requests, 5)
	testing.expect_value(t, family_lookups, 1)
	for _ in 0 ..< 3 {
		write, found := endpoint(&env, .Write)
		testing.expect(t, found && write.authority == "gmail.googleapis.com")
	}
	testing.expect_value(t, family_lookups, 2)

	for find in ([]proc(id: string) -> (^registry.Family, bool) {
		proc(id: string) -> (^registry.Family, bool) {
			family_lookups += 1
			return nil, false
		},
		proc(id: string) -> (^registry.Family, bool) {
			family_lookups += 1
			return &tokenless, true
		},
	}) {
		refused := Env{client = &client, find_family = find}
		family_lookups = 0
		for _ in 0 ..< 2 {
			_, st := fetch(&refused, API_PREFIX + "profile", 64, context.temp_allocator)
			testing.expect_value(t, st, Status.Unimplemented)
		}
		testing.expect_value(t, refused.requests, 0)
		testing.expect_value(t, family_lookups, 2)
	}
}

@(test)
store_rejects_a_foreign_or_corrupt_head :: proc(t: ^testing.T) {
	check_family_lookups(t)
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)
	s, st := store_open(path, true)
	testing.expect_value(t, st, Status.Ok)
	defer store_close(&s)
	testing.expect_value(t, store_create(&s, key), Status.Ok)
	// Another principal or account derives another key and finds no head.
	other := collection_key("p2", req, context.temp_allocator)
	_, found, lst := store_load(&s, other, context.allocator)
	testing.expect(t, !found)
	testing.expect_value(t, lst, Status.Ok)
	// A head whose bound data differs from its key is corrupt.
	testing.expect(t, exec(&s, "UPDATE heads SET bound='tampered'"))
	_, found, lst = store_load(&s, key, context.allocator)
	testing.expect(t, !found)
	testing.expect_value(t, lst, Status.Storage)
	// A read only open of a missing file creates nothing.
	_, ost := store_open(fmt.tprintf("%s/missing.db", root), false)
	testing.expect_value(t, ost, Status.Storage)
}

// A load sees one committed generation, even when a writer commits between the
// read of the rows and the read of their attachments.
@(test)
load_reads_one_committed_generation :: proc(t: ^testing.T) {
	root := make_root(t)
	path := fmt.tprintf("%s/gmail.db", root)
	defer {
		for suffix in ([]string{"-wal", "-shm"}) {
			posix.unlink(strings.clone_to_cstring(fmt.tprintf("%s%s", path, suffix), context.temp_allocator))
		}
		drop_root(root)
	}
	req, _ := parse({"collect", "--account", "acct1", "--q", "x"})
	key := collection_key("p1", req, context.temp_allocator)
	writer, wst := store_open(path, true)
	testing.expect_value(t, wst, Status.Ok)
	defer store_close(&writer)
	// Write ahead logging lets the writer commit while the reader holds a snapshot.
	testing.expect(t, exec(&writer, "PRAGMA journal_mode=WAL"))
	testing.expect_value(t, store_create(&writer, key), Status.Ok)
	Second :: struct {
		t:    ^testing.T,
		s:    ^Store,
		key:  string,
		runs: int,
		ok:   bool, // the commit inside the load is known to have landed
	}
	commit_page_of :: proc(t: ^testing.T, s: ^Store, key, id, next: string) -> bool {
		c, found, st := store_load(s, key, context.allocator)
		defer collection_destroy(&c)
		if !testing.expect(t, found && st == .Ok) {return false}
		items := [?]Item{item_of(id, "t1")}
		atts := [?]Attachment{att_of(id, "a1", "1")}
		pg := Page{gen = c.gen, cursor = strings.clone(c.cursor, context.temp_allocator), items = items[:], next = next, attachments = atts[:]}
		before := c.gen
		if !testing.expect_value(t, page_commit(&c, pg, .Granted, false), Status.Ok) {return false}
		wrote, uncertain := store_commit_page(s, key, before, pg, &c)
		testing.expect_value(t, wrote, Status.Ok)
		testing.expect(t, !uncertain)
		return may_continue(wrote, uncertain, .Ok)
	}
	if !commit_page_of(t, &writer, key, "A", "p2") {return}

	reader, rst := store_open(path, true)
	testing.expect_value(t, rst, Status.Ok)
	defer store_close(&reader)
	second := Second{t = t, s = &writer, key = key}
	reader.after_rows_data = &second // lifetime: second outlives the load below
	reader.after_rows = proc(data: rawptr) {
		x := (^Second)(data)
		x.runs += 1
		x.ok = commit_page_of(x.t, x.s, x.key, "B", "")
	}
	old, found, st := store_load(&reader, key, context.allocator)
	testing.expect(t, found && st == .Ok)
	defer collection_destroy(&old)
	testing.expect_value(t, second.runs, 1)
	// The load has ended its snapshot. Nothing more is done after an unknown
	// commit.
	if !second.ok {return}
	testing.expect_value(t, old.gen, u64(1))
	testing.expect_value(t, len(old.rows), 1)
	testing.expect_value(t, len(old.attachments), 1)
	testing.expect_value(t, old.cursor, "p2")
	reader.after_rows = nil
	fresh, again, ast := store_load(&reader, key, context.allocator)
	testing.expect(t, again && ast == .Ok)
	defer collection_destroy(&fresh)
	testing.expect_value(t, fresh.gen, u64(2))
	testing.expect_value(t, len(fresh.rows), 2)
	testing.expect_value(t, len(fresh.attachments), 2)
	testing.expect(t, fresh.done)

	// A missing head and a bad row both release the transaction: a new one opens.
	_, absent, mst := store_load(&reader, "no-such-key", context.allocator)
	testing.expect(t, !absent && mst == .Ok)
	testing.expect(t, exec(&reader, "BEGIN IMMEDIATE"))
	testing.expect(t, exec(&reader, "ROLLBACK"))
	testing.expect(t, exec(&writer, "UPDATE attachments SET status='bogus'"))
	_, bad, bst := store_load(&reader, key, context.allocator)
	testing.expect(t, !bad && bst == .Storage)
	testing.expect(t, exec(&reader, "BEGIN IMMEDIATE"))
	testing.expect(t, exec(&reader, "ROLLBACK"))
}
