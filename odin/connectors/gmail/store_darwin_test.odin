#+test
#+build darwin
package gmail

import "base:runtime"
import "core:fmt"
import "core:mem"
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
// so the handle may not be used again before a reconciliation. offers, when
// given, counts the pages that reach the store.
@(private)
publish ::proc(s: ^Store, key: string, c: ^Collection, ids: []string, next: string, offers: ^int = nil) -> (st: Status, uncertain: bool) {
	before := c.gen
	// Invalid is no answer of a commit: the page was never offered.
	cursor, cerr := strings.clone(c.cursor, context.temp_allocator)
	if cerr != nil {return .Invalid, false}
	rows, built := items(..ids)
	if !built {return .Invalid, false}
	pg := Page{gen = c.gen, cursor = cursor, items = rows, next = next}
	if st = page_admit(c, .Granted, false); st != .Ok {return}
	if st = page_commit(c, pg, .Granted, false); st != .Ok {return}
	if offers != nil {offers^ += 1}
	return store_commit_page(s, key, before, pg, c)
}

// Whether a scenario may go on with its handle.
@(private)
may_continue :: proc(st: Status, uncertain: bool, want: Status) -> bool {
	return !uncertain && st == want
}

// The guard itself, with a recorder of its own: an unknown or unexpected outcome
// is recorded and stops the scenario, and the matching certain one goes on.
@(private = "file")
check_commit_guard :: proc(t: ^testing.T) {
	rows := [?]struct {
		st:        Status,
		uncertain: bool,
		want:      Status,
		reports:   int,
		goes_on:   bool,
	} {
		{.Ok, false, .Ok, 0, true},
		{.Ok, true, .Ok, 1, false},
		{.Stale, false, .Stale, 0, true},
		{.Stale, true, .Stale, 1, false},
		{.Storage, false, .Storage, 0, true},
		{.Storage, true, .Storage, 1, false},
		{.Storage, false, .Ok, 1, false},
		{.Ok, true, .Stale, 2, false},
	}
	for row in rows {
		reports := 0
		goes_on := settled(row.st, row.uncertain, row.want, &reports, count_report)
		testing.expectf(t, goes_on == row.goes_on && reports == row.reports, "%v %v for %v: %v after %d reports", row.st, row.uncertain, row.want, goes_on, reports)
	}
	// A missing head, a failed load, and both.
	for row in ([]struct {found: bool, st: Status, goes_on: bool}{{true, .Ok, true}, {false, .Ok, false}, {true, .Storage, false}, {false, .Storage, false}}) {
		reports := 0
		goes_on := loaded_head(row.found, row.st, &reports, count_report)
		testing.expectf(t, goes_on == row.goes_on && reports == (row.goes_on ? 0 : 1), "load %v %v: %v after %d reports", row.found, row.st, goes_on, reports)
	}
	// An empty head, where a row is about to be read.
	for row in ([]struct {got, want: int, goes_on: bool}{{1, 1, true}, {0, 1, false}, {0, 2, false}}) {
		reports := 0
		goes_on := holds_rows(row.got, row.want, &reports, count_report)
		testing.expectf(t, goes_on == row.goes_on && reports == (row.goes_on ? 0 : 1), "rows %d of %d: %v after %d reports", row.got, row.want, goes_on, reports)
	}
}

// The request of args. Arguments that do not parse are reported once, and the
// caller stops.
@(private)
reported_request :: proc(args: []string, data: rawptr, report: Report, loc := #caller_location) -> (Request, bool) {
	req, st := parse(args)
	if st != .Ok {
		report(data, "the arguments do not parse", loc)
		return {}, false
	}
	return req, true
}

// The parsed request and the whole key of a scenario. Each failure is reported
// once and the caller stops: an empty key, left by a refused allocation, would
// name another collection.
@(private)
keyed_request :: proc(args: []string, principal: string, keys: mem.Allocator, data: rawptr, report: Report, loc := #caller_location) -> (req: Request, key: string, ok: bool) {
	req = reported_request(args, data, report, loc) or_return
	key = collection_key(principal, req, keys)
	if key == "" {
		report(data, "there is no memory for the key", loc)
		return {}, "", false
	}
	return req, key, true
}

// keyed_request for a command of a test. The key lives in temporary memory.
@(private)
scenario :: proc(t: ^testing.T, command, q: string, principal := "p1", loc := #caller_location) -> (Request, string, bool) {
	return keyed_request({command, "--account", "acct1", "--q", q}, principal, context.temp_allocator, t, report_to_test, loc)
}

// publish with the expected status. A scenario stops on false.
@(private)
published :: proc(t: ^testing.T, s: ^Store, key: string, c: ^Collection, ids: []string, next: string, want := Status.Ok, loc := #caller_location, offers: ^int = nil) -> bool {
	st, uncertain := publish(s, key, c, ids, next, offers)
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
refused_copies :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	_, key, keyed := scenario(t, "collect", "x")
	if !keyed {return}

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
	if !confirmed_absent(path, calls.data, calls.report) {return}

	writer, wst := store_open(path, true)
	if !testing.expect_value(t, wst, Status.Ok) {return}
	defer store_close(&writer)
	if !testing.expect_value(t, store_create(&writer, key), Status.Ok) {return}
	seed, found, sst := calls_load(calls, &writer, key)
	defer collection_destroy(&seed)
	if !loaded_head(found, sst, calls.data, calls.report) {return}
	if !calls_published(calls, &writer, key, &seed, {"A"}, "p2") {return}

	// A load ends its transaction: the same handle can begin another one.
	reading := refusing(len("COMMIT") + 1)
	held: Collection
	there: bool
	lst: Status
	{
		context.temp_allocator = flaky_allocator(&reading)
		held, there, lst = calls_load(calls, &writer, key)
	}
	defer collection_destroy(&held)
	if !loaded_head(there, lst, calls.data, calls.report) {return}
	// The load left no transaction open. A lock that is not given back ends with
	// the handle, which then writes nothing more.
	if !calls_begin(calls, &writer, "BEGIN IMMEDIATE") || !calls_rollback(calls, &writer) {return}

	// A page that is reported as written is durable for another handle.
	before := held.gen
	more, built := items("B")
	cursor, cerr := strings.clone(held.cursor, context.temp_allocator)
	if !calls_step(calls, built && cerr == nil, "the next page was not built") {return}
	pg := Page{gen = held.gen, cursor = cursor, items = more}
	if !testing.expect_value(t, page_commit(&held, pg, .Granted, false), Status.Ok) {return}
	writing := refusing(len("COMMIT") + 1)
	wrote: Status
	uncertain: bool
	{
		context.temp_allocator = flaky_allocator(&writing)
		wrote, uncertain = store_commit_page(&writer, key, before, pg, &held)
	}
	if !calls_committed(calls, wrote, uncertain, .Ok) {return}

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
	fresh, fst := calls_open(calls, path, false)
	defer store_close(&fresh)
	// A handle that did not open holds no database to read.
	if !needed(fst == .Ok, "the store does not reopen", calls.data, calls.report) {return}
	landed, again, ast := calls_load(calls, &fresh, key)
	defer collection_destroy(&landed)
	if !loaded_head(again, ast, calls.data, calls.report) || !holds_rows(len(landed.rows), 2, calls.data, calls.report) {return}
	testing.expect_value(t, landed.gen, before + 1)
	testing.expect(t, landed.done)
	testing.expect_value(t, landed.cursor, "")
	testing.expect_value(t, landed.rows[1].id, "B")
	testing.expect_value(t, len(landed.cursors), 1)
	if len(landed.cursors) == 1 {
		testing.expect_value(t, landed.cursors[0], "p2")
	}
	absent, aok := prepare(&fresh, "SELECT account FROM mailboxes")
	testing.expect(t, aok && sqlite3_step(absent.h) == SQLITE_DONE, "the refused SQL ran")
	sqlite3_finalize(absent.h)
}

// refused_copies as it is, and then with one fault at each step that the next
// one depends on: one report, and nothing after the faulted call.
@(private = "file")
check_refused_copies :: proc(t: ^testing.T) {
	clean := Calls{report = report_to_test, data = t}
	refused_copies(t, &clean)
	testing.expect(t, clean.opens == 1 && clean.loads == 3 && clean.commits == 2, "another number of store calls")
	Row :: struct {
		fault:                  Fault,
		at:                     int,
		opens, loads, commits: int,
	}
	rows := [?]Row {
		{.Open_Failed, 1, 1, 2, 2},
		{.Commit_Doubted, 1, 0, 1, 1}, // the seed
		{.Commit_Doubted, 2, 0, 2, 2}, // the page whose COMMIT has no copy
		{.Head_Missing, 3, 1, 3, 2},
		{.Head_Failed, 3, 1, 3, 2},
		{.Head_Empty, 3, 1, 3, 2},
		{.Begin_Refused, 1, 0, 2, 1},
		{.Rollback_Refused, 1, 0, 2, 1},
		{.Step_Refused, 1, 0, 2, 1}, // the next page
	}
	for row in rows {
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = row.fault, at = row.at}
		refused_copies(t, &calls)
		testing.expectf(t, reports == 1 && calls.opens == row.opens && calls.loads == row.loads && calls.commits == row.commits,
			"%v at %d: %d reports, %d opens, %d loads, %d commits", row.fault, row.at, reports, calls.opens, calls.loads, calls.commits)
	}
}

// The rows of a page whose digest is measured: the first ones with snippet and
// the last with last. ok is false when the rows or an id had no memory.
@(private = "file")
measured_rows :: proc(count: int, snippet, last: string) -> (rows: []Item, ok: bool) {
	built, err := make([]Item, count, context.temp_allocator)
	if err != nil {return nil, false}
	for i in 0 ..< count {
		id := fmt.tprintf("m%02d", i)
		if len(id) == 0 {return nil, false}
		built[i] = Item{id, "t1", snippet if i < count - 1 else last}
	}
	return built, true
}

// The answer of digest may be MAX_OUTPUT bytes, the envelope counted, and not
// one more. Snippets with quotes and line breaks grow when they are written.
@(private = "file")
digest_cap :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	ctx := Context{principal = "p1"}
	s, st := store_open(path, true)
	defer store_close(&s)
	if !calls_step(calls, len(path) > 0 && st == .Ok, "the store does not open") {return}

	// 17 messages of 60000 bytes and a last one that takes up the rest.
	ROWS :: 18
	plain, perr := strings.repeat("x", 59_996, context.temp_allocator)
	if !calls_step(calls, perr == nil, "there is no filler") {return}
	snippet, serr := strings.concatenate({`"\`, "\n\t", plain}, context.temp_allocator)
	if !calls_step(calls, serr == nil, "there is no snippet") {return}
	room := MAX_OUTPUT - len(`{"ok":true,"data":`) - len("}")
	probe := collection_make(context.allocator)
	defer collection_destroy(&probe)
	first, made_first := measured_rows(ROWS, snippet, "")
	if !calls_step(calls, made_first, "there are no rows") {return}
	if !calls_step(calls, page_commit(&probe, Page{items = first}, .Granted, false) == .Ok, "the measured page is refused") {return}
	bare, made := digest(&probe, context.allocator)
	defer delete(bare)
	if !calls_step(calls, made, "the measured digest was not rendered") {return}
	// Each further byte of the last snippet is one byte of output.
	pad := room - len(bare)
	if !calls_step(calls, pad > 0 && pad < 60_000, "the padding is out of range") {return}

	// In the last row the items end exactly at the bound, two bytes past atcap
	// with its closing brackets, and one of them has an attachment.
	tail := [1]Attachment{att_of("m00", "k", "1")}
	if !calls_step(calls, tail[0].filename == "k.txt", "unexpected attachment filename") {return}
	for row in ([]struct {
		q:     string,
		extra: int,
		atts:  []Attachment,
		want:  Status,
	}{{"atcap", 0, nil, .Ok}, {"over", 1, nil, .Limit}, {"tail", 2, tail[:], .Limit}}) {
		req, key, keyed := scenario(t, "digest", row.q)
		if !keyed {return}
		if !calls_step(calls, store_create(&s, key) == .Ok, "there is no new head") {return}
		c, found, lst := store_load(&s, key, context.allocator)
		defer collection_destroy(&c)
		if !calls_step(calls, found && lst == .Ok, "there is no head to build on") {return}
		last, lerr := strings.repeat("x", pad + row.extra, context.temp_allocator)
		if !calls_step(calls, lerr == nil, "there is no last snippet") {return}
		rows, built := measured_rows(ROWS, snippet, last)
		if !calls_step(calls, built, "there are no rows") {return}
		pg := Page{items = rows, attachments = row.atts}
		if !calls_step(calls, page_commit(&c, pg, .Granted, false) == .Ok, "the page is refused") {return}
		calls.commits += 1
		wrote, uncertain := store_commit_page(&s, key, 0, pg, &c)
		if !calls_step(calls, wrote == .Ok && !uncertain, "the page was not written") {return}

		env := Env{ctx = &ctx, store_root = root}
		out := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out)
		if !calls_step(calls, strings.write_string(&out, "kept|") == len("kept|"), "there is no prefix") {return}
		rendered = 0
		calls.digests += 1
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
		calls.compared += 1
	}
}

// What digest_cap had done when step at was refused: each of the three rows
// writes its page at step 14, 21 or 28 and is rendered after its prefix at step
// 15, 22 or 29.
@(private = "file")
digest_cap_counts :: proc(t: ^testing.T, calls: ^Calls, at: int) {
	offers, runs := 3, 3
	if at > 0 {
		offers, runs = 0, 0
		for step in ([]int{14, 21, 28}) {
			if step <= at {offers += 1}
			if step + 1 < at {runs += 1}
		}
	}
	testing.expectf(t, calls.commits == offers && calls.digests == runs && calls.compared == runs,
		"step %d refused: %d offers, %d digests, %d compared", at, calls.commits, calls.digests, calls.compared)
}

// What digest_absence had done when step at was refused. The one page is
// offered at step 8.
@(private = "file")
digest_absence_counts :: proc(t: ^testing.T, calls: ^Calls, at: int) {
	offers := 1 if at == 0 || at >= 8 else 0
	runs: int
	switch {
	case at == 0:
		runs = 6
	case at <= 2:
		runs = 0
	case at == 3:
		runs = 2
	case at == 4:
		runs = 3
	case:
		runs = 4
	}
	testing.expectf(t, calls.commits == offers && calls.digests == runs && calls.compared == runs,
		"step %d refused: %d offers, %d digests, %d compared", at, calls.commits, calls.digests, calls.compared)
}

// A digest says "not collected" only for a folder, file or key that is not
// there; a store that cannot be opened is a storage failure. Nothing is made.
@(private = "file")
digest_absence :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	cpath, cerr := strings.clone_to_cstring(path, context.temp_allocator)
	if !calls_step(calls, len(path) > 0 && cerr == nil, "there is no path") {return}
	// A scenario that stops with the directory in the way still removes it.
	defer posix.rmdir(cpath)
	collected, key, ckeyed := scenario(t, "digest", "x")
	other, _, okeyed := scenario(t, "digest", "y")
	if !ckeyed || !okeyed {return}
	ctx := Context{principal = "p1"}

	run :: proc(t: ^testing.T, calls: ^Calls, ctx: ^Context, folder: string, req: Request, want: Status, reason: Reason, output := "", loc := #caller_location) {
		env := Env{ctx = ctx, store_root = folder}
		out := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&out)
		calls.digests += 1
		testing.expect_value(t, run_digest(&env, req, &out), want, loc = loc)
		testing.expect_value(t, env.reason, reason, loc = loc)
		testing.expect_value(t, env.requests, 0, loc = loc)
		testing.expect_value(t, strings.to_string(out), output, loc = loc)
		calls.compared += 1
	}
	nowhere := fmt.tprintf("%s/none", root)
	if !calls_step(calls, len(nowhere) > 0, "there is no missing path") {return}
	run(t, calls, &ctx, nowhere, collected, .Invalid, .Not_Collected)
	if !confirmed_absent(nowhere, calls.data, calls.report) {return}
	run(t, calls, &ctx, root, collected, .Invalid, .Not_Collected)
	if !confirmed_absent(path, calls.data, calls.report) {return}

	if !calls_step(calls, posix.mkdir(cpath, transmute(posix.mode_t)u16(0o700)) == .OK, "there is no directory in the way") {return}
	run(t, calls, &ctx, root, collected, .Storage, .None)
	if !calls_step(calls, posix.rmdir(cpath) == .OK, "the directory stays") {return}

	// Without the path of the database there is no answer about it.
	short := refusing(len(path))
	{
		context.temp_allocator = flaky_allocator(&short)
		run(t, calls, &ctx, root, collected, .Storage, .None)
	}
	testing.expect_value(t, short.refused, len(path))

	want: string
	{
		s, st := store_open(path, true)
		defer store_close(&s)
		if !calls_step(calls, st == .Ok, "the store does not open") {return}
		if !calls_step(calls, store_create(&s, key) == .Ok, "there is no new head") {return}
		c, found, lst := store_load(&s, key, context.allocator)
		defer collection_destroy(&c)
		if !calls_step(calls, found && lst == .Ok, "there is no head to build on") {return}
		if !calls_step(calls, published(t, &s, key, &c, {"A"}, "", offers = &calls.commits), "the page was not published") {return}
		text, rendered_it := digest(&c, context.temp_allocator)
		if !calls_step(calls, rendered_it, "the digest was not rendered") {return}
		werr: mem.Allocator_Error
		want, werr = strings.concatenate({`{"ok":true,"data":`, text, "}"}, context.temp_allocator)
		if !calls_step(calls, werr == nil, "the expected answer was not kept") {return}
	}
	run(t, calls, &ctx, root, other, .Invalid, .Not_Collected)
	run(t, calls, &ctx, root, collected, .Ok, .None, want)
}

// A COMMIT that a reader blocks is uncertain. It is never a success, and the
// reopened store decides what landed before any further page.
@(private = "file")
uncertain_commit :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	_, key, keyed := scenario(t, "collect", "x")
	if !keyed {return}
	writer, wst := store_open(path, true)
	defer store_close(&writer)
	if !calls_step(calls, wst == .Ok, "the store does not open") {return}
	if !calls_step(calls, store_create(&writer, key) == .Ok, "there is no new head") {return}
	c, found, lst := store_load(&writer, key, context.allocator)
	defer collection_destroy(&c)
	if !calls_step(calls, found && lst == .Ok, "there is no head to build on") {return}

	reader, rst := store_open(path, false)
	defer store_close(&reader)
	if !calls_step(calls, rst == .Ok, "the reader does not open") {return}
	if !calls_step(calls, calls_lock(calls, &reader), "the reader holds no lock") {return}
	before := c.gen
	// One attempt. The scenarios stop here, and so nothing else uses writer.
	calls.commits += 1
	wrote, uncertain := publish(&writer, key, &c, {"A"}, "p2")
	if !calls_step(calls, wrote == .Storage && uncertain, "the blocked COMMIT is not uncertain") {return}
	testing.expect(t, !may_continue(wrote, uncertain, .Ok))
	if !calls_step(calls, exec(&reader, "ROLLBACK"), "the read lock was not released") {return}

	// The uncertain writer is retired. Only a live fresh handle reconciles.
	store_close(&writer)
	fresh, fst := store_open(path, true)
	writer = fresh
	if !calls_step(calls, fst == .Ok, "the store does not reopen") {return}
	// Nothing landed: the head is where it was and the page is not there.
	if !calls_step(calls, store_reconcile(&writer, key, before, &c) == .Storage, "the reconciliation says otherwise") {return}
	durable, there, dst := store_load(&writer, key, context.allocator)
	defer collection_destroy(&durable)
	if !calls_step(calls, there && dst == .Ok, "there is no durable head") {return}
	testing.expect_value(t, durable.gen, before)
	testing.expect_value(t, len(durable.rows), 0)
}

// A page of count messages and ten attachments each, both in reverse order.
@(private = "file")
reversed_page :: proc(count: int) -> (Page, bool) {
	rows, rerr := make([]Item, count, context.temp_allocator)
	atts, aerr := make([]Attachment, 10 * count, context.temp_allocator)
	if rerr != nil || aerr != nil {return {}, false}
	for i in 0 ..< count {
		id, ok := named(context.temp_allocator, "m%04d", count - 1 - i)
		if !ok {return {}, false}
		row, built := built_item(id, "t1", context.temp_allocator)
		if !built {return {}, false}
		rows[i] = row
	}
	for i in 0 ..< len(atts) {
		n := len(atts) - 1 - i
		message, ok := named(context.temp_allocator, "m%04d", n / 10)
		key, keyed := named(context.temp_allocator, "k%d", n % 10)
		if !ok || !keyed {return {}, false}
		att, built := built_att(message, key, "1", context.temp_allocator)
		if !built {return {}, false}
		atts[i] = att
	}
	return Page{items = rows, next = "p2", attachments = atts}, true
}

// keyed_request, then an open store with its head. Each failure is reported
// once and nothing after it is tried.
@(private = "file")
insert_setup :: proc(path: string, args: []string, keys: mem.Allocator, data: rawptr, report: Report, loc := #caller_location) -> (s: Store, key: string, ok: bool) {
	_, named, keyed := keyed_request(args, "p1", keys, data, report, loc)
	if !keyed {return}
	key = named
	opened, st := store_open(path, true)
	if st != .Ok || store_create(&opened, key) != .Ok {
		store_close(&opened)
		report(data, "the store is not ready", loc)
		return
	}
	return opened, key, true
}

// The setup guard with a refused key and with refused arguments: one report
// each, and no store is opened, so that no head is made.
@(private = "file")
check_insert_setup :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)

	reports := 0
	refusal := Flaky{backing = context.temp_allocator, fail_at = 1}
	s, key, ok := insert_setup(path, {"collect", "--account", "acct1", "--q", "x"}, flaky_allocator(&refusal), &reports, count_report)
	defer store_close(&s)
	testing.expect(t, !ok && key == "")
	testing.expect_value(t, refusal.calls, 1)
	testing.expect(t, refusal.refused > 0)
	testing.expect_value(t, reports, 1)
	_ = confirmed_absent(path, t, report_to_test)

	reports = 0
	unused := Flaky{backing = context.temp_allocator}
	bad, none, parsed := insert_setup(path, {"collect", "--account"}, flaky_allocator(&unused), &reports, count_report)
	defer store_close(&bad)
	testing.expect(t, !parsed && none == "")
	testing.expect_value(t, unused.calls, 0)
	testing.expect_value(t, reports, 1)
	_ = confirmed_absent(path, t, report_to_test)

	// The shared parse and key step that every other scenario stops on.
	for row in ([]struct {args: []string, fail_at: int}{{{"collect", "--account"}, 0}, {{"collect", "--account", "acct1", "--q", "x"}, 1}}) {
		reports = 0
		keys := Flaky{backing = context.temp_allocator, fail_at = row.fail_at}
		request, name, keyed := keyed_request(row.args, "p1", flaky_allocator(&keys), &reports, count_report)
		testing.expect(t, !keyed && name == "" && request == Request{})
		testing.expect_value(t, reports, 1)
	}
}

// The commit prepares each statement once and reads each attachment once,
// whatever the order and number of the page.
@(private = "file")
check_insert_work :: proc(t: ^testing.T) {
	for count in ([]int{50, 100}) {
		root := make_root(t)
		defer drop_root(root)
		path := fmt.tprintf("%s/gmail.db", root)
		fail :: proc(data: rawptr, what: string, loc: runtime.Source_Code_Location) {
			testing.expect((^testing.T)(data), false, what, loc = loc)
		}
		s, key, ready := insert_setup(path, {"collect", "--account", "acct1", "--q", "x"}, context.temp_allocator, t, fail)
		defer store_close(&s)
		if !ready {return}
		c := collection_make(context.allocator)
		defer collection_destroy(&c)
		pg, made := reversed_page(count)
		if !testing.expect(t, made) {return}
		if !testing.expect_value(t, page_commit(&c, pg, .Granted, false), Status.Ok) {return}

		// The part of the last message fails after every other one was written.
		if !testing.expect(t, exec(&s, "CREATE TRIGGER late BEFORE INSERT ON attachments WHEN NEW.message='m0049' AND NEW.att='k9' BEGIN SELECT RAISE(ABORT,'injected'); END")) {return}
		if count == 50 {
			failed, unsure := store_commit_page(&s, key, 0, pg, &c)
			if !committed(t, failed, unsure, .Storage) {return}
			none, found, lst := store_load(&s, key, context.allocator)
			defer collection_destroy(&none)
			if !testing.expect(t, found && lst == .Ok) {return}
			testing.expect(t, none.gen == 0 && len(none.rows) == 0 && len(none.attachments) == 0)
		}
		if !testing.expect(t, exec(&s, "DROP TRIGGER late")) {return}

		statements_prepared, attachments_visited = 0, 0
		wrote, uncertain := store_commit_page(&s, key, 0, pg, &c)
		if !committed(t, wrote, uncertain, .Ok) {return}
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
		if !committed(t, wrote, uncertain, .Ok) {return}
		testing.expect_value(t, statements_prepared, 4)
		testing.expect_value(t, attachments_visited, 2)

		// A writer behind the head prepares only the head.
		statements_prepared = 0
		late, unsure := store_commit_page(&s, key, 0, pg, &c)
		if !committed(t, late, unsure, .Stale) {return}
		testing.expect_value(t, statements_prepared, 1)

		d, found, lst := store_load(&s, key, context.allocator)
		defer collection_destroy(&d)
		if !testing.expect(t, found && lst == .Ok) {return}
		testing.expect(t, same_collection(&c, &d))
		testing.expect_value(t, len(d.rows), count + 1)
		testing.expect_value(t, len(d.attachments), 10 * count + 1)
	}
}

@(test)
store_commits_reload_and_dedup_across_restart :: proc(t: ^testing.T) {
	check_commit_guard(t)
	check_insert_setup(t)
	check_insert_work(t)
	refuse_each_step(t, uncertain_commit)
	check_refused_copies(t)
	check_kept_digests(t)
	check_moved_continuation(t)
	refuse_each_step(t, digest_absence, digest_absence_counts)
	refuse_each_step(t, digest_cap, digest_cap_counts)
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	_, key, keyed := scenario(t, "collect", "x")
	if !keyed {return}
	{
		s, st := store_open(path, true)
		if !testing.expect_value(t, st, Status.Ok) {return}
		defer store_close(&s)
		if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
		testing.expect_value(t, store_create(&s, key), Status.Invalid)
		c, found, lst := store_load(&s, key, context.allocator)
		defer collection_destroy(&c)
		if !headed(t, found, lst) {return}
		if !published(t, &s, key, &c, {"A", "B"}, "p2") {return}
	}
	// A fresh handle sees exactly the committed prefix and resumes from it.
	s, st := store_open(path, true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	c, found, lst := store_load(&s, key, context.allocator)
	defer collection_destroy(&c)
	if !headed(t, found, lst) {return}
	prefix := Held{ids = {"A", "B"}, cursor = "p2", gen = 1, calls = 1}
	if !expect_holds(t, &c, prefix) {return}
	if !published(t, &s, key, &c, {"B", "C"}, "") {return}
	d, dfound, dst := store_load(&s, key, context.allocator)
	defer collection_destroy(&d)
	if !headed(t, dfound, dst) {return}
	all := Held{ids = {"A", "B", "C"}, consumed = {"p2"}, gen = 2, calls = 2, done = true}
	if !expect_holds(t, &d, all) {return}
	// As many rows under another name, another consumed token and one read too
	// many are not this state.
	other := all
	other.ids = {"A", "B", "D"}
	testing.expect(t, !holds(&d, other))
	other = all
	other.consumed = {"p3"}
	testing.expect(t, !holds(&d, other))
	other = all
	other.calls = 3
	testing.expect(t, !holds(&d, other))
}

// Two writers load the same head and the second commit loses. Each load is
// judged before the next call starts.
@(private = "file")
stale_writer :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	defer drop_root(root)
	path := fmt.tprintf("%s/gmail.db", root)
	_, key, keyed := scenario(t, "collect", "x")
	if !keyed {return}
	s, st := store_open(path, true)
	if !testing.expect_value(t, st, Status.Ok) {return}
	defer store_close(&s)
	if !testing.expect_value(t, store_create(&s, key), Status.Ok) {return}
	first, ffound, fst := calls_load(calls, &s, key)
	defer collection_destroy(&first)
	if !loaded_head(ffound, fst, calls.data, calls.report) {return}
	second, sfound, sst := calls_load(calls, &s, key)
	defer collection_destroy(&second)
	if !loaded_head(sfound, sst, calls.data, calls.report) {return}
	if !needed(same_collection(&first, &second), "the writers start from different heads", calls.data, calls.report) {return}
	if !calls_published(calls, &s, key, &first, {"A"}, "p2") {return}
	if !calls_published(calls, &s, key, &second, {"Z"}, "p9", want = .Stale) {return}
	c, found, lst := calls_load(calls, &s, key)
	defer collection_destroy(&c)
	if !loaded_head(found, lst, calls.data, calls.report) || !holds_rows(len(c.rows), 1, calls.data, calls.report) {return}
	testing.expect_value(t, c.rows[0].id, "A")
	testing.expect_value(t, c.cursor, "p2")
	testing.expect_value(t, c.gen, u64(1))
}

@(test)
store_refuses_stale_generation_without_writing :: proc(t: ^testing.T) {
	clean := Calls{report = report_to_test, data = t}
	stale_writer(t, &clean)
	testing.expect(t, clean.loads == 3 && clean.commits == 2, "another number of store calls")
	Row :: struct {
		fault:          Fault,
		at:             int,
		loads, commits: int,
	}
	rows := [?]Row {
		{.Head_Missing, 1, 1, 0},
		{.Head_Failed, 1, 1, 0},
		{.Head_Missing, 2, 2, 0},
		{.Head_Failed, 2, 2, 0},
		{.Commit_Doubted, 1, 2, 1},
		{.Commit_Doubted, 2, 2, 2},
		{.Head_Missing, 3, 3, 2},
		{.Head_Failed, 3, 3, 2},
		{.Head_Empty, 3, 3, 2},
	}
	for row in rows {
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = row.fault, at = row.at}
		stale_writer(t, &calls)
		testing.expectf(t, reports == 1 && calls.loads == row.loads && calls.commits == row.commits,
			"%v at %d: %d reports, %d loads, %d commits", row.fault, row.at, reports, calls.loads, calls.commits)
	}
}

// The families asked for, in order. Each side has names of its own here, so
// that the endpoint tells which row supplied it.
@(private = "file")
Asked :: struct {
	ids:   [8]string, // literals of production code
	count: int,
}

@(private = "file", thread_local)
asked: Asked

@(private = "file")
read_family: registry.Family = {id = "gmail", hosts = {"read.invalid"}, credential_hosts = {"token.read.invalid"}}
@(private = "file")
write_family: registry.Family = {id = "gmail-write", hosts = {"write.invalid"}, credential_hosts = {"token.write.invalid"}}
@(private = "file")
tokenless: registry.Family = {id = "gmail", hosts = {"read.invalid"}}

@(private = "file")
note :: proc(id: string) {
	if asked.count < len(asked.ids) {asked.ids[asked.count] = id}
	asked.count += 1
}

// Whether exactly these families were asked for, in this order.
@(private = "file")
asked_for :: proc(a: Asked, want: ..string) -> bool {
	if a.count != len(want) || a.count > len(a.ids) {return false}
	for id, i in want {
		if a.ids[i] != id {return false}
	}
	return true
}

// A family is looked up once per command and side, however many requests follow.
// A missing family, or one that names no host for the token, sends nothing and
// is not remembered. The client was never opened, so nothing is dialed.
@(private = "file")
check_family_lookups :: proc(t: ^testing.T) {
	// The check refuses the other side at the same count.
	wrong := Asked{ids = {0 = "gmail", 1 = "gmail"}, count = 2}
	testing.expect(t, !asked_for(wrong, "gmail", "gmail-write"))
	testing.expect(t, asked_for(wrong, "gmail", "gmail"))

	split :: proc(id: string) -> (^registry.Family, bool) {
		note(id)
		switch id {
		case "gmail":       return &read_family, true
		case "gmail-write": return &write_family, true
		}
		return nil, false
	}
	client: transport.Client
	env := Env{client = &client, find_family = split}
	asked = {}
	for _ in 0 ..< 5 {
		_, st := fetch(&env, API_PREFIX + "profile", 64, context.temp_allocator)
		testing.expect_value(t, st, Status.Transport)
	}
	testing.expect_value(t, env.requests, 5)
	testing.expect(t, asked_for(asked, "gmail"))
	testing.expect_value(t, env.endpoints[.Read], Endpoint{"read.invalid", "token.read.invalid"})
	for _ in 0 ..< 3 {
		write, found := endpoint(&env, .Write)
		testing.expect(t, found && write == Endpoint{"write.invalid", "token.write.invalid"})
	}
	testing.expect(t, asked_for(asked, "gmail", "gmail-write"))

	for find in ([]proc(id: string) -> (^registry.Family, bool) {
		proc(id: string) -> (^registry.Family, bool) {
			note(id)
			return nil, false
		},
		proc(id: string) -> (^registry.Family, bool) {
			note(id)
			return &tokenless, true
		},
	}) {
		refused := Env{client = &client, find_family = find}
		asked = {}
		for _ in 0 ..< 2 {
			_, st := fetch(&refused, API_PREFIX + "profile", 64, context.temp_allocator)
			testing.expect_value(t, st, Status.Unimplemented)
		}
		testing.expect_value(t, refused.requests, 0)
		testing.expect(t, asked_for(asked, "gmail", "gmail"))
	}
}

// Another key finds no head, a head whose bound data was changed is refused and
// a read only open of a missing file creates nothing. Every step is needed by
// the next. swapped gives the lookup of the foreign key this key, a success that
// must not be there, whose collection is released and after which nothing
// follows.
@(private = "file")
foreign_and_corrupt_head :: proc(t: ^testing.T, calls: ^Calls, swapped: bool) {
	root := make_root(t)
	defer drop_root(root)
	path := db_path(root)
	_, key, keyed := scenario(t, "collect", "x")
	_, other, okeyed := scenario(t, "collect", "x", "p2")
	if !keyed || !okeyed {return}
	s, st := calls_open(calls, path, true)
	defer store_close(&s)
	if !needed(st == .Ok, "the store does not open", calls.data, calls.report) {return}
	if !needed(calls_create(calls, &s, key) == .Ok, "there is no new head", calls.data, calls.report) {return}
	seed, seeded, sst := calls_load(calls, &s, key)
	defer collection_destroy(&seed)
	if !loaded_head(seeded, sst, calls.data, calls.report) {return}
	if !calls_published(calls, &s, key, &seed, {"A"}, "p2") {return}

	// Another principal or account derives another key and finds no head.
	stranger, found, lst := calls_load(calls, &s, key if swapped else other)
	defer collection_destroy(&stranger)
	if !needed(!found && lst == .Ok, "another key finds a head", calls.data, calls.report) {return}
	// A head whose bound data differs from its key is corrupt.
	if !calls_statement(calls, &s, "UPDATE heads SET bound='tampered'") {return}
	broken, there, bst := calls_load(calls, &s, key)
	defer collection_destroy(&broken)
	if !needed(!there && bst == .Storage, "the changed head is read", calls.data, calls.report) {return}
	missing := fmt.tprintf("%s/missing.db", root)
	if !confirmed_absent(missing, calls.data, calls.report) {return}
	reader, ost := calls_open(calls, missing, false)
	defer store_close(&reader)
	testing.expect_value(t, ost, Status.Storage)
	_ = confirmed_absent(missing, calls.data, calls.report)
}

// The clean scenario, then each prerequisite refused: one report and nothing
// after it.
@(private = "file")
check_foreign_and_corrupt_head :: proc(t: ^testing.T) {
	clean := Calls{report = report_to_test, data = t}
	foreign_and_corrupt_head(t, &clean, false)
	testing.expect(t, clean.opens == 2 && clean.creates == 1 && clean.loads == 3 && clean.commits == 1 && clean.statements == 1, "another number of store calls")
	Row :: struct {
		fault:                                       Fault,
		at:                                          int,
		swapped:                                     bool,
		opens, creates, loads, commits, statements: int,
	}
	rows := [?]Row {
		{.Open_Failed, 1, false, 1, 0, 0, 0, 0},
		{.Create_Refused, 1, false, 1, 1, 0, 0, 0},
		{.Head_Missing, 1, false, 1, 1, 1, 0, 0},
		{.Commit_Doubted, 1, false, 1, 1, 1, 1, 0},
		{.Head_Failed, 2, false, 1, 1, 2, 1, 0},
		{.Head_Empty, 2, false, 1, 1, 2, 1, 0},
		{.Statement_Refused, 1, false, 1, 1, 2, 1, 1},
		{.Head_Missing, 3, false, 1, 1, 3, 1, 1},
		{.Head_Empty, 3, false, 1, 1, 3, 1, 1},
		// The unexpected success: the foreign lookup finds the head.
		{.None, 0, true, 1, 1, 2, 1, 0},
	}
	for row in rows {
		track: mem.Tracking_Allocator
		mem.tracking_allocator_init(&track, context.allocator)
		defer mem.tracking_allocator_destroy(&track)
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = row.fault, at = row.at}
		{
			context.allocator = mem.tracking_allocator(&track)
			foreign_and_corrupt_head(t, &calls, row.swapped)
		}
		testing.expectf(t, reports == 1 && calls.opens == row.opens && calls.creates == row.creates && calls.loads == row.loads && calls.commits == row.commits && calls.statements == row.statements,
			"%v at %d: %d reports, %d opens, %d creates, %d loads, %d commits, %d statements", row.fault, row.at, reports, calls.opens, calls.creates, calls.loads, calls.commits, calls.statements)
		testing.expectf(t, len(track.allocation_map) == 0 && len(track.bad_free_array) == 0, "%v at %d holds memory", row.fault, row.at)
	}
}

@(test)
store_rejects_a_foreign_or_corrupt_head :: proc(t: ^testing.T) {
	check_family_lookups(t)
	check_corrupt_head(t)
	check_cursor_history(t)
	check_blob_cursors(t)
	check_corrupt_rows(t)
	check_corrupt_attachments(t)
	check_history_bounds(t)
	check_call_ceiling(t)
	check_absence_probe(t)
	check_record_copies(t)
	check_absent_file(t)
	check_foreign_and_corrupt_head(t)
}

// What the writer commits while the reader's load is between its reads.
@(private = "file")
Second :: struct {
	// lifetime: the scenario's, which outlives the load that runs the hook.
	calls: ^Calls,
	s:     ^Store,
	key:   string,
	runs:  int,
	ok:    bool, // the commit inside the load is known to have landed
}

// One page of id with an attachment, on the head that s holds. On false there
// was one report and the page may or may not have been offered.
@(private = "file")
commit_page_of :: proc(calls: ^Calls, s: ^Store, key: string, $id: string, next: string) -> bool {
	c, found, st := store_load(s, key, context.allocator)
	defer collection_destroy(&c)
	if !calls_step(calls, found && st == .Ok, "there is no head to build on") {return false}
	items := [?]Item{item_of(id, "t1")}
	atts := [?]Attachment{att_of(id, "a1", "1")}
	cursor, cerr := strings.clone(c.cursor, context.temp_allocator)
	if !calls_step(calls, cerr == nil, "there is no copy of the cursor") {return false}
	pg := Page{gen = c.gen, cursor = cursor, items = items[:], next = next, attachments = atts[:]}
	before := c.gen
	if !calls_step(calls, page_commit(&c, pg, .Granted, false) == .Ok, "the page is not admitted") {return false}
	wrote, uncertain := store_commit_page(s, key, before, pg, &c)
	return calls_step(calls, wrote == .Ok && !uncertain, "the page was not written")
}

// A load sees one committed generation, even when a writer commits between the
// read of the rows and the read of their attachments.
@(private = "file")
one_generation :: proc(t: ^testing.T, calls: ^Calls) {
	root := make_root(t)
	path := db_path(root)
	defer {
		for suffix in ([]string{"-wal", "-shm"}) {
			name, err := strings.clone_to_cstring(fmt.tprintf("%s%s", path, suffix), context.temp_allocator)
			if err == nil {posix.unlink(name)}
		}
		drop_root(root)
	}
	_, key, keyed := scenario(t, "collect", "x")
	if !keyed {return}
	writer, wst := store_open(path, true)
	defer store_close(&writer)
	if !calls_step(calls, wst == .Ok, "the store does not open") {return}
	// Write ahead logging lets the writer commit while the reader holds a snapshot.
	if !calls_step(calls, exec(&writer, "PRAGMA journal_mode=WAL"), "there is no write ahead log") {return}
	if !calls_step(calls, store_create(&writer, key) == .Ok, "there is no new head") {return}
	if !commit_page_of(calls, &writer, key, "A", "p2") {return}

	reader, rst := store_open(path, true)
	defer store_close(&reader)
	if !calls_step(calls, rst == .Ok, "the reader does not open") {return}
	second := Second{calls = calls, s = &writer, key = key}
	reader.after_rows_data = &second // lifetime: second outlives the load below
	reader.after_rows = proc(data: rawptr) {
		x := (^Second)(data)
		x.runs += 1
		x.ok = commit_page_of(x.calls, x.s, x.key, "B", "")
	}
	old, found, st := store_load(&reader, key, context.allocator)
	defer collection_destroy(&old)
	// The load has ended its snapshot. A commit that failed inside it was
	// reported there, and nothing more is done after it.
	if second.runs > 0 && !second.ok {return}
	if !calls_step(calls, found && st == .Ok && second.runs == 1, "the load did not span the second commit") {return}
	// The rows and attachments as they were written, file names and snippets
	// included.
	first_att := Attachment{message = "A", key = "a1", part = "1", filename = "a1.txt", mime = "text/plain", size = 3, status = .Extracted, category = "text_attachment", summary = "abc"}
	second_att := Attachment{message = "B", key = "a1", part = "1", filename = "a1.txt", mime = "text/plain", size = 3, status = .Extracted, category = "text_attachment", summary = "abc"}
	testing.expect_value(t, old.gen, u64(1))
	testing.expect_value(t, old.cursor, "p2")
	if !holds_rows(len(old.rows), 1, calls.data, calls.report) || !holds_rows(len(old.attachments), 1, calls.data, calls.report) {return}
	testing.expect_value(t, old.rows[0], Item{"A", "t1", "s-A"})
	testing.expect_value(t, old.attachments[0], first_att)
	reader.after_rows = nil
	fresh, again, ast := store_load(&reader, key, context.allocator)
	defer collection_destroy(&fresh)
	if !calls_step(calls, again && ast == .Ok, "there is no new head to read") {return}
	testing.expect_value(t, fresh.gen, u64(2))
	testing.expect(t, fresh.done)
	if !holds_rows(len(fresh.rows), 2, calls.data, calls.report) || !holds_rows(len(fresh.attachments), 2, calls.data, calls.report) {return}
	testing.expect_value(t, fresh.rows[0], Item{"A", "t1", "s-A"})
	testing.expect_value(t, fresh.rows[1], Item{"B", "t1", "s-B"})
	testing.expect_value(t, fresh.attachments[0], first_att)
	testing.expect_value(t, fresh.attachments[1], second_att)

	// A missing head and a bad row both release the transaction: a new one opens.
	missing, absent, mst := store_load(&reader, "no-such-key", context.allocator)
	defer collection_destroy(&missing)
	testing.expect(t, !absent && mst == .Ok)
	if !calls_step(calls, exec(&reader, "BEGIN IMMEDIATE"), "the absent load left its transaction open") {return}
	if !calls_step(calls, exec(&reader, "ROLLBACK"), "the lock was not released") {return}
	if !calls_step(calls, exec(&writer, "UPDATE attachments SET status='bogus'"), "there is no bad row") {return}
	broken, bad, bst := store_load(&reader, key, context.allocator)
	defer collection_destroy(&broken)
	testing.expect(t, !bad && bst == .Storage)
	if !calls_step(calls, exec(&reader, "BEGIN IMMEDIATE"), "the bad load left its transaction open") {return}
	if !calls_step(calls, exec(&reader, "ROLLBACK"), "the lock was not released") {return}
}

@(test)
load_reads_one_committed_generation :: proc(t: ^testing.T) {
	refuse_each_step(t, one_generation)
}
