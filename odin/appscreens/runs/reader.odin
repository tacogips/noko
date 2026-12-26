#+build darwin
// The reader behind the screen. It runs on the worker thread only.
//
// Reading a row does not disturb a run: the owner lock is probed only when a
// journal exists, and only if the row is new, was Running at the last look or
// its journal changed. Ended runs are read once (invariant I6).
//
// A round lists the runs folder once and works through that listing in batches
// of at most MAX_BATCH reads. The next call after a complete round, or a full
// refresh, lists again.
package runs_screen

import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:unicode/utf8"

import appmodel "../../appmodel"
import appservice "../../appservice"
import runhome "../../runhome"
import runhost "../../runhost"

// Identity of a journal file: a change means new content.
Stamp :: struct {
	device, inode, size:  u64,
	seconds, nanoseconds: i64,
}

// The effects of the reader. Production binds runhome and runhost.
Store :: struct {
	user:    rawptr,
	// Newest first, allocated from a: an arena that the reader releases as a whole.
	numbers: proc(user: rawptr, home: string, a: mem.Allocator) -> ([]u64, runhome.Failure),
	inspect: proc(user: rawptr, home: string, n: u64) -> (runhome.Facts, runhome.Failure),
	stamp:   proc(user: rawptr, home: string, n: u64) -> Stamp,
	status:  proc(user: rawptr, home: string, n: u64, report: ^runhost.Report),
	cancel:  proc(user: rawptr, home: string, n: u64) -> Cancel_Code,
}

@(private)
Kept :: struct {
	row:   Row,
	stamp: Stamp,
	old:   bool, // a refresh or a cancel asks for a new read
}

Reader :: struct {
	store:     Store,
	home:      string, // lifetime: borrowed from Env, which outlives the hub
	allocator: mem.Allocator,
	report:    ^runhost.Report, // large, reused zeroed for each row
	scratch:   virtual.Arena, // reset after the listing and after each row
	// The listing of the current round, by value, and which of its entries the
	// round has dealt with, whether a row came of it or not.
	listed:    [MAX_RUNS]u64, // newest first
	listed_n:  int,
	handled:   [MAX_RUNS]bool,
	kept:      [dynamic]Kept, // newest first
	next:      [dynamic]Kept,
	total:     int,
	loading:   bool, // the last round is not complete
	published: bool,
	last_total: int,
	last_loading: bool,
	last_rows: [dynamic]Row,
}

reader_open :: proc(store: Store, home: string, a: mem.Allocator) -> (^Reader, bool) {
	r, err := new(Reader, a)
	if err != nil {return nil, false}
	r.store, r.home, r.allocator = store, home, a
	report, rerr := new(runhost.Report, a)
	kept, kerr := make([dynamic]Kept, 0, MAX_RUNS, a)
	next, nerr := make([dynamic]Kept, 0, MAX_RUNS, a)
	rows, lerr := make([dynamic]Row, 0, MAX_RUNS, a)
	r.report, r.kept, r.next, r.last_rows = report, kept, next, rows
	if rerr != nil || kerr != nil || nerr != nil || lerr != nil || virtual.arena_init_growing(&r.scratch) != nil {
		reader_close(r)
		return nil, false
	}
	return r, true
}

reader_close :: proc(r: ^Reader) {
	if r == nil {return}
	virtual.arena_destroy(&r.scratch)
	free(r.report, r.allocator)
	delete(r.kept)
	delete(r.next)
	delete(r.last_rows)
	free(r, r.allocator)
}

// Cuts at a character boundary; invalid bytes are kept for the frame builder to
// replace.
@(private)
fill :: proc(out: []u8, text: string) -> int {
	end := min(len(text), len(out))
	if end < len(text) {
		for end > 0 && !utf8.rune_start(text[end]) {end -= 1}
	}
	return copy(out, text[:end])
}

@(private)
set_workflow :: proc(row: ^Row, bytes: []u8) {
	coord, ok := runhost.catalog_snapshot_decode(bytes)
	if !ok || len(coord.id) > len(row.workflow) {return}
	row.workflow_n = copy(row.workflow[:], coord.id)
	row.version = coord.sequence
}

// The rules of session_row (odin/cmd/noko/default_session_darwin.odin), in the
// same order. present is false for an entry that vanished.
@(private)
read_row :: proc(r: ^Reader, n: u64) -> (row: Row, present: bool) {
	row.number = n
	facts, failure := r.store.inspect(r.store.user, r.home, n)
	if failure.reason == .None && !facts.present {return row, false}
	evidence := runhome.Evidence{private = failure.reason == .None && facts.private, journal = facts.journal}
	if evidence.private && evidence.journal {
		r.report^ = {}
		{
			// The status path was written for a process that ends: its
			// allocations live until the scratch arena is reset.
			context.allocator = virtual.arena_allocator(&r.scratch)
			r.store.status(r.store.user, r.home, n, r.report)
		}
		code := string(r.report.code[:r.report.code_len])
		evidence.busy = strings.has_prefix(code, "busy")
		if r.report.kind == .View_Report {
			view := &r.report.view
			evidence.readable = true
			evidence.terminal = view.has_terminal
			evidence.pending = view.has_pending
			if view.has_terminal {
				switch view.terminal.cause {
				case .Succeeded: evidence.ending = .Completed
				case .Cancelled: evidence.ending = .Cancelled
				case .None: evidence.ending = .Nonterminal
				case .Failed, .Step_Limit, .Timeout, .Stalled, .Ambiguous, .Exhausted, .Internal, .Out_Of_Memory:
					evidence.ending = .Failed
				}
				cause := runhost.session_status({terminal = view.terminal}).cause
				row.cause_n = fill(row.cause[:], cause)
			}
			row.steps = view.used
			if view.has_pending {
				row.question_n = fill(row.question[:], string(view.pending_prompt[:view.pending_prompt_len]))
			}
			if view.has_snapshot {set_workflow(&row, view.snapshot[:view.snapshot_n])}
		}
	}
	if row.workflow_n == 0 && facts.snapshot_n > 0 {set_workflow(&row, facts.snapshot[:facts.snapshot_n])}
	row.state = runhome.classify(evidence)
	return row, true
}

@(private)
failure_problem :: proc(problem: ^appmodel.Problem, failure: runhome.Failure) {
	switch failure.reason {
	case .No_Home:
		appmodel.problem_set(problem, "HOME is not set.")
	case .Too_Many:
		appmodel.problem_set(problem, "There are too many runs.")
	case .Unsafe, .IO:
		if failure.why.cause != .None {
			text := [appmodel.MAX_PROBLEM]u8{}
			n := copy(text[:], "The runs folder cannot be used: ")
			n += copy(text[n:], failure.why.part)
			n += copy(text[n:], " ")
			n += copy(text[n:], approot_cause_text(failure.why.cause))
			n += copy(text[n:], ".")
			appmodel.problem_set(problem, string(text[:n]))
			return
		}
		appmodel.problem_set(problem, "The runs folder cannot be read.")
	case .None, .Full, .Contended:
		appmodel.problem_set(problem, "The runs folder cannot be read.")
	}
}

@(private)
same_rows :: proc(r: ^Reader, rows: []Kept) -> bool {
	if len(rows) != len(r.last_rows) {return false}
	for k, i in rows {
		if k.row != r.last_rows[i] {return false}
	}
	return true
}

// Starts a round. The numbers and their count are copied out of the scratch
// arena before it is released; no slice of the listing is kept.
@(private = "file")
list_round :: proc(r: ^Reader, problem: ^appmodel.Problem) -> bool {
	defer free_all(virtual.arena_allocator(&r.scratch))
	numbers, failure := r.store.numbers(r.store.user, r.home, virtual.arena_allocator(&r.scratch))
	if failure.reason != .None {
		failure_problem(problem, failure)
		return false
	}
	r.total = len(numbers)
	r.listed_n = copy(r.listed[:], numbers)
	return true
}

reader_read :: proc(r: ^Reader, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
	free_all(virtual.arena_allocator(&r.scratch))
	if full || !r.loading {
		if !list_round(r, problem) {return .Failed}
		r.handled = {}
		if full {
			for &k in r.kept {k.old = true}
		}
	}
	clear(&r.next)
	handled := r.handled // committed with the rows of this batch
	reads := 0
	pending := false // a row was left for the next batch
	j := 0
	for n, i in r.listed[:r.listed_n] {
		for j < len(r.kept) && r.kept[j].row.number > n {j += 1}
		has := j < len(r.kept) && r.kept[j].row.number == n
		if handled[i] || (has && !r.kept[j].old && ended(r.kept[j].row.state)) {
			if has {append(&r.next, r.kept[j])}
			handled[i] = true
			continue
		}
		if reads >= MAX_BATCH {
			pending = true
			if has {append(&r.next, r.kept[j])}
			continue
		}
		if stop != nil && appservice.signal_stopped(stop) {return .Unchanged}
		// Once per row and round, only when the row can be read now, and before
		// the read, so that a change during it is seen next time.
		stamp := r.store.stamp(r.store.user, r.home, n)
		if has && !r.kept[j].old && (r.kept[j].row.state == .Waiting || r.kept[j].row.state == .Nonterminal) {
			when MUTANT != "poll_idle" {
				if stamp == r.kept[j].stamp {
					append(&r.next, r.kept[j])
					handled[i] = true
					continue
				}
			}
		}
		row, present := read_row(r, n)
		free_all(virtual.arena_allocator(&r.scratch))
		reads += 1
		handled[i] = true
		if present {append(&r.next, Kept{row = row, stamp = stamp})}
	}
	r.kept, r.next = r.next, r.kept
	r.handled = handled
	r.loading = pending

	if r.published && !pending && r.total == r.last_total && !r.last_loading && same_rows(r, r.kept[:]) {
		return .Unchanged
	}
	data, ok := appmodel.draft_new(draft, Data)
	if !ok {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed
	}
	rows, rerr := make([]Row, len(r.kept), draft.allocator)
	if rerr != nil {
		appmodel.problem_set(problem, "Not enough memory.")
		return .Failed
	}
	active := 0
	for k, i in r.kept {
		rows[i] = k.row
		if live(k.row.state) {active += 1}
	}
	data^ = {rows = rows, total = r.total, active = active, loading = pending}
	clear(&r.last_rows)
	for k in r.kept {
		append(&r.last_rows, k.row)
	}
	r.published, r.last_total, r.last_loading = true, r.total, pending
	return .More if pending else .Published
}

reader_act :: proc(r: ^Reader, action: appmodel.Action) -> u8 {
	if action.verb != VERB_CANCEL {return appmodel.CODE_UNSUPPORTED}
	n := action.key
	free_all(virtual.arena_allocator(&r.scratch))
	facts, failure := r.store.inspect(r.store.user, r.home, n)
	if failure.reason != .None || !facts.present || !facts.private || !facts.journal {
		return u8(Cancel_Code.Unavailable)
	}
	code: Cancel_Code
	{
		context.allocator = virtual.arena_allocator(&r.scratch)
		code = r.store.cancel(r.store.user, r.home, n)
	}
	free_all(virtual.arena_allocator(&r.scratch))
	for &k in r.kept {
		if k.row.number == n {k.old = true}
	}
	// A round in progress reads the run again.
	for listed, i in r.listed[:r.listed_n] {
		if listed == n {r.handled[i] = false}
	}
	return u8(code)
}
