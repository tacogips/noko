#+test
#+build darwin
package gmail

// The guards of the durable scenarios: what a later step needs is judged, a
// failure is one report and nothing follows it. Faults are injected here too.

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:sys/posix"
import "core:testing"

// Records one thing that differs from what a scenario needs.
@(private)
Report :: #type proc(data: rawptr, what: string, loc: runtime.Source_Code_Location)

// What a commit answered against what a scenario needs. Every difference is
// reported, and false says that nothing may follow on the handle.
@(private)
settled :: proc(st: Status, uncertain: bool, want: Status, data: rawptr, report: Report, loc := #caller_location) -> bool {
	if st != want {report(data, "the commit answered another status", loc)}
	if uncertain {report(data, "the outcome of the commit is unknown", loc)}
	return may_continue(st, uncertain, want)
}

// What a later step needs. False is reported, and nothing may follow.
@(private)
needed :: proc(ok: bool, what: string, data: rawptr, report: Report, loc := #caller_location) -> bool {
	if !ok {report(data, what, loc)}
	return ok
}

// Whether a load gave a head that a scenario may build on.
@(private)
loaded_head :: proc(found: bool, st: Status, data: rawptr, report: Report, loc := #caller_location) -> bool {
	return needed(found && st == .Ok, "there is no head to build on", data, report, loc)
}

// Whether a head holds the rows that a scenario is about to index.
@(private)
holds_rows :: proc(got, want: int, data: rawptr, report: Report, loc := #caller_location) -> bool {
	return needed(got == want, "the head holds another number of rows", data, report, loc)
}

@(private)
report_to_test :: proc(data: rawptr, what: string, loc: runtime.Source_Code_Location) {
	testing.expect((^testing.T)(data), false, what, loc = loc)
}

// loaded_head for a test.
@(private)
headed :: proc(t: ^testing.T, found: bool, st: Status, loc := #caller_location) -> bool {
	return loaded_head(found, st, t, report_to_test, loc)
}

// settled for a test.
@(private)
committed :: proc(t: ^testing.T, st: Status, uncertain: bool, want: Status, loc := #caller_location) -> bool {
	return settled(st, uncertain, want, t, report_to_test, loc)
}

// Counts the reports of a scenario that runs with an injected fault.
@(private)
count_report :: proc(data: rawptr, what: string, loc: runtime.Source_Code_Location) {
	(^int)(data)^ += 1
}

@(private)
Fault :: enum {
	None,
	Open_Failed,
	Head_Missing, // no head, and no error
	Head_Failed,
	Head_Empty, // a head without rows
	Commit_Doubted, // written, and reported as unknown
	Parts_Dropped, // the head without its attachments
	Parts_Renamed, // as many attachments, the first under another key
	Cursor_Refused, // no memory for the copy of the live cursor
	Transition_Refused, // the page is staged for another generation
	Statement_Refused, // a setup statement is not run
	Create_Refused, // no new head
	Lock_Refused, // no read lock
	Begin_Refused, // no write or exclusive lock
	Rollback_Refused, // the lock is not given back
	Usage_Refused, // the budget row is not read
	Step_Refused, // a gated step is judged as failed
}

// The store calls whose answer a scenario judges before its next step. Each one
// is counted, and call number at of the faulted kind answers with the fault.
// reconciles counts reconcile_commit, which is never faulted. digests counts
// runs of run_digest and compared the blocks that check their output. copies counts the
// cursor copies of calls_stage, one before each of its transitions. statements
// counts setup statements, runs the dispatched collection runs, steps the runs
// of the provider host and reads its reads of the budget row.
@(private)
Calls :: struct {
	report:                             Report,
	// lifetime: owned by whoever runs the scenario with this value.
	data:                               rawptr,
	fault:                              Fault,
	at:                                 int,
	opens, loads, commits, reconciles: int,
	copies:                             int,
	creates, locks, statements, runs:   int,
	begins, rollbacks, reads, steps:    int,
	gated:                              int, // calls of calls_step
	digests, compared:                  int,
}

// One step that a later one depends on. The caller has made it and says in ok
// what came of it; call number at of Step_Refused judges it as failed. On false
// there is one report and nothing may follow. A caller that owns what the step
// opened defers its release before asking.
@(private)
calls_step :: proc(c: ^Calls, ok: bool, what: string, loc := #caller_location) -> bool {
	c.gated += 1
	refused := c.fault == .Step_Refused && c.gated == c.at
	return needed(ok && !refused, what, c.data, c.report, loc)
}

// Runs a scenario whose dependencies are gated by calls_step, clean and then
// once more with each step refused in turn. A refused step is one report, and
// no later step runs, so nothing that depends on it is sent, offered or
// compared. counts judges what each run did, at being the refused step and 0 the
// clean run.
@(private)
refuse_each_step :: proc(t: ^testing.T, run: proc(t: ^testing.T, calls: ^Calls), counts: proc(t: ^testing.T, calls: ^Calls, at: int) = nil, loc := #caller_location) {
	clean := Calls{report = report_to_test, data = t}
	run(t, &clean)
	testing.expect(t, clean.gated > 0, "the scenario has no gated step", loc = loc)
	if counts != nil {counts(t, &clean, 0)}
	for at in 1 ..= clean.gated {
		reports := 0
		calls := Calls{report = count_report, data = &reports, fault = .Step_Refused, at = at}
		run(t, &calls)
		testing.expectf(t, reports == 1 && calls.gated == at, "step %d refused: %d reports, %d steps", at, reports, calls.gated, loc = loc)
		if counts != nil {counts(t, &calls, at)}
	}
}

// A statement that a scenario depends on, such as a trigger or an update of the
// budget row. A refusal is one report, and nothing may follow: without fail_row
// the page that has to fail would land.
@(private)
calls_statement :: proc(c: ^Calls, s: ^Store, sql: string, loc := #caller_location) -> bool {
	c.statements += 1
	refused := c.fault == .Statement_Refused && c.statements == c.at
	return needed(!refused && exec(s, sql), "the setup statement failed", c.data, c.report, loc)
}

// Takes the lock that sql names. On false nothing is held by this call and no
// ROLLBACK may follow it.
@(private)
calls_begin :: proc(c: ^Calls, s: ^Store, sql: string, loc := #caller_location) -> bool {
	c.begins += 1
	refused := c.fault == .Begin_Refused && c.begins == c.at
	return needed(!refused && exec(s, sql), "a transaction or lock lingers", c.data, c.report, loc)
}

// Gives the lock back. On false it may still be held until s is closed.
@(private)
calls_rollback :: proc(c: ^Calls, s: ^Store, loc := #caller_location) -> bool {
	c.rollbacks += 1
	refused := c.fault == .Rollback_Refused && c.rollbacks == c.at
	return needed(!refused && exec(s, "ROLLBACK"), "the transaction did not end", c.data, c.report, loc)
}

// The budget row of key. On false it says nothing and may not be compared.
@(private)
calls_usage :: proc(c: ^Calls, s: ^Store, key: string, loc := #caller_location) -> (Usage, bool) {
	c.reads += 1
	if c.fault == .Usage_Refused && c.reads == c.at {
		needed(false, "the budget row is not read", c.data, c.report, loc)
		return {}, false
	}
	u, st := usage_read(s, key)
	return u, needed(st == .Ok, "the budget row is not read", c.data, c.report, loc)
}

// Whether no budget row is stored under key. usage_read answers Storage for a
// missing and for a bad row alike, so the rows are counted. A probe that fails
// is a report and never an absence.
@(private)
no_budget :: proc(s: ^Store, key: string, data: rawptr, report: Report, loc := #caller_location) -> bool {
	h, ok := prepare(s, "SELECT count(*) FROM budgets WHERE key=?1")
	if !needed(ok, "the budget probe does not prepare", data, report, loc) {return false}
	defer sqlite3_finalize(h.h)
	if !needed(bind_text(h, 1, key), "the budget probe does not bind", data, report, loc) {return false}
	if !needed(sqlite3_step(h.h) == SQLITE_ROW, "the budget probe has no answer", data, report, loc) {return false}
	return needed(sqlite3_column_int64(h.h, 0) == 0, "there is a budget row", data, report, loc)
}

// True only when the system says that path names nothing. A name that could not
// be copied, a lookup that failed for another cause and a file that is there are
// each one report.
@(private)
confirmed_absent :: proc(path: string, data: rawptr, report: Report, loc := #caller_location) -> bool {
	cpath, err := strings.clone_to_cstring(path, context.temp_allocator)
	if !needed(len(path) > 0 && err == nil, "the path was not copied", data, report, loc) {return false}
	info: posix.stat_t
	got := posix.lstat(cpath, &info)
	why := posix.errno()
	if !needed(got != .OK, "there is a file", data, report, loc) {return false}
	return needed(why == .ENOENT, "the absence was not confirmed", data, report, loc)
}

// The probe accepts a missing name alone: an empty file that was left behind, a
// lookup that fails otherwise and a refused copy of the name are reports.
@(private)
check_absent_file :: proc(t: ^testing.T) {
	root := make_root(t)
	defer drop_root(root)
	// drop_root removes a file of this name.
	left, lerr := strings.concatenate({root, "/gmail.db"}, context.temp_allocator)
	below, berr := strings.concatenate({left, "/child"}, context.temp_allocator)
	missing, merr := strings.concatenate({root, "/none"}, context.temp_allocator)
	cleft, cerr := strings.clone_to_cstring(left, context.temp_allocator)
	if !testing.expect(t, lerr == nil && berr == nil && merr == nil && cerr == nil) {return}
	fd := posix.open(cleft, {.WRONLY, .CREAT, .EXCL}, {.IRUSR, .IWUSR})
	if !testing.expect(t, fd >= 0, "the empty file was not made") {return}
	if !testing.expect(t, posix.close(fd) == .OK) {return}

	reports := 0
	testing.expect(t, confirmed_absent(missing, &reports, count_report) && reports == 0)
	testing.expect(t, !confirmed_absent(left, &reports, count_report) && reports == 1)
	// A name below a file is not missing: the lookup itself fails.
	testing.expect(t, !confirmed_absent(below, &reports, count_report) && reports == 2)
	refusal := Flaky{backing = context.temp_allocator, fail_at = 1}
	found: bool
	{
		context.temp_allocator = flaky_allocator(&refusal)
		found = confirmed_absent(missing, &reports, count_report)
	}
	testing.expect(t, !found && reports == 3 && refusal.refused > 0)
}

// The one text column that sql gives, kept in allocator. False, after one report,
// when it was not read, not kept or is empty, so that two failures never compare
// as an unchanged record.
@(private)
kept_record :: proc(s: ^Store, sql: string, allocator: mem.Allocator, data: rawptr, report: Report, loc := #caller_location) -> (string, bool) {
	h, ok := prepare(s, sql)
	if !needed(ok, "the record query does not prepare", data, report, loc) {return "", false}
	defer sqlite3_finalize(h.h)
	if !needed(sqlite3_step(h.h) == SQLITE_ROW, "there is no record", data, report, loc) {return "", false}
	text: string
	kept := col_kept(h, 0, allocator, &text)
	return text, needed(kept && len(text) > 0, "the record was not kept", data, report, loc)
}

@(private)
calls_open :: proc(c: ^Calls, path: string, write: bool) -> (Store, Status) {
	c.opens += 1
	if c.fault == .Open_Failed && c.opens == c.at {return {}, .Storage}
	return store_open(path, write)
}

@(private)
calls_create :: proc(c: ^Calls, s: ^Store, key: string) -> Status {
	c.creates += 1
	if c.fault == .Create_Refused && c.creates == c.at {return .Storage}
	return store_create(s, key)
}

// Takes a shared lock on s, which makes another writer's COMMIT fail.
@(private)
calls_lock :: proc(c: ^Calls, s: ^Store) -> bool {
	c.locks += 1
	if c.fault == .Lock_Refused && c.locks == c.at {return false}
	return exec(s, "BEGIN; SELECT count(*) FROM heads")
}

// The caller destroys the collection, as after store_load.
@(private)
calls_load :: proc(c: ^Calls, s: ^Store, key: string) -> (Collection, bool, Status) {
	c.loads += 1
	if c.loads == c.at {
		#partial switch c.fault {
		case .Head_Missing:
			return {}, false, .Ok
		case .Head_Failed:
			return {}, false, .Storage
		case .Head_Empty:
			return collection_make(context.allocator), true, .Ok
		case .Parts_Dropped, .Parts_Renamed:
			coll, found, st := store_load(s, key, context.allocator)
			if c.fault == .Parts_Dropped {
				for &a in coll.attachments {attachment_free(&a, coll.alloc)}
				clear(&coll.attachments)
			} else if len(coll.attachments) > 0 {
				delete(coll.attachments[0].key, coll.alloc)
				// Without memory the key stays empty, which is another key too.
				coll.attachments[0].key, _ = strings.clone("other", coll.alloc)
			}
			return coll, found, st
		}
	}
	return store_load(s, key, context.allocator)
}

// settled for the answer of a commit, after the fault of this call.
@(private)
calls_committed :: proc(c: ^Calls, st: Status, uncertain: bool, want: Status, loc := #caller_location) -> bool {
	c.commits += 1
	doubted := c.fault == .Commit_Doubted && c.commits == c.at
	return settled(st, uncertain || doubted, want, c.data, c.report, loc)
}

// publish judged as calls_committed. A scenario stops on false.
@(private)
calls_published :: proc(c: ^Calls, s: ^Store, key: string, coll: ^Collection, ids: []string, next: string, want := Status.Ok, loc := #caller_location) -> bool {
	st, uncertain := publish(s, key, coll, ids, next)
	return calls_committed(c, st, uncertain, want, loc)
}

// The digest of c in allocator. False, after one report, when it could not be
// rendered or kept, so that two failures never compare as equal texts.
@(private)
kept_digest :: proc(c: ^Collection, allocator: mem.Allocator, data: rawptr, report: Report, loc := #caller_location) -> (string, bool) {
	text, ok := digest(c, allocator)
	if !needed(ok && text != "", "the digest was not rendered", data, report, loc) {return "", false}
	return text, true
}

// Whether both collections render and give the same bytes. Both are rendered
// first, each into an allocator that frees as a whole.
@(private)
same_digests :: proc(a, b: ^Collection, into_a, into_b: mem.Allocator, data: rawptr, report: Report, loc := #caller_location) -> bool {
	x, xok := kept_digest(a, into_a, data, report, loc)
	y, yok := kept_digest(b, into_b, data, report, loc)
	if !xok || !yok {return false}
	return needed(x == y, "the digests differ", data, report, loc)
}
