#+test
#+build darwin
package gmail

// The guards of the durable scenarios: what a later step needs is judged, a
// failure is one report and nothing follows it. Faults are injected here too.

import "base:runtime"
import "core:mem"
import "core:strings"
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
	Trigger_Refused, // a trigger is not installed or removed
	Create_Refused, // no new head
	Lock_Refused, // no read lock
}

// The store calls whose answer a scenario judges before its next step. Each one
// is counted, and call number at of the faulted kind answers with the fault.
// reconciles counts reconcile_commit, which is never faulted. copies counts the
// cursor copies of calls_stage, one before each of its transitions. triggers
// counts installed and removed triggers, runs the dispatched collection runs.
@(private)
Calls :: struct {
	report:                             Report,
	// lifetime: owned by whoever runs the scenario with this value.
	data:                               rawptr,
	fault:                              Fault,
	at:                                 int,
	opens, loads, commits, reconciles: int,
	copies:                             int,
	creates, locks, triggers, runs:     int,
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
