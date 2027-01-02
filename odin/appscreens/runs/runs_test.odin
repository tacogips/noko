#+test
#+build darwin
package runs_screen

import "core:fmt"
import "core:mem"
import "core:testing"

import appmodel "../../appmodel"
import appservice "../../appservice"
import appshell "../../appshell"
import barcheck "../../appshell/barcheck"
import decide "../../appshell/decide"
import runhome "../../runhome"
import runhost "../../runhost"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"

@(private = "file")
Kind :: enum u8 {
	Completed,
	Cancelled,
	Failed,
	Running,
	Waiting,
	Nonterminal,
	Unsafe,
	Not_Recorded,
	Corrupt,
	Terminal_None,
	Vanished,
}

@(private = "file")
Fake :: struct {
	numbers:      [dynamic]u64, // newest first
	kinds:        map[u64]Kind,
	stamps:       map[u64]u64,
	failure:      runhome.Failure,
	status_calls: int,
	cancel_calls: int,
	cancelled:    u64,
	cancel_code:  Cancel_Code,
	numbers_calls: int,
	stamp_calls:  int,
	touch:        u64, // the journal of this run changes while it is read
}

@(private = "file")
fake_numbers :: proc(user: rawptr, home: string, a: mem.Allocator) -> ([]u64, runhome.Failure) {
	f := (^Fake)(user)
	f.numbers_calls += 1
	if f.failure.reason != .None {return nil, f.failure}
	// Capacity beyond the length, as a listing grown by appending has it.
	out, err := make([dynamic]u64, len(f.numbers), 2 * len(f.numbers) + 8, a)
	if err != nil {return nil, {reason = .IO}}
	copy(out[:], f.numbers[:])
	// safety: a is the reader's arena, released as a whole; the slice is never deleted.
	return out[:], {}
}

@(private = "file")
fake_inspect :: proc(user: rawptr, home: string, n: u64) -> (facts: runhome.Facts, failure: runhome.Failure) {
	f := (^Fake)(user)
	kind := f.kinds[n]
	if kind == .Vanished {return}
	facts.present = true
	facts.private = kind != .Unsafe
	facts.journal = kind != .Unsafe && kind != .Not_Recorded
	buf: [runhost.CATALOG_SNAPSHOT_MAX]u8
	size, ok := runhost.catalog_snapshot_encode({id = "daily", sequence = 3}, &buf)
	if ok {facts.snapshot_n = copy(facts.snapshot[:], buf[:size])}
	return
}

@(private = "file")
fake_stamp :: proc(user: rawptr, home: string, n: u64) -> Stamp {
	f := (^Fake)(user)
	f.stamp_calls += 1
	return {inode = n, size = f.stamps[n]}
}

@(private = "file")
fake_status :: proc(user: rawptr, home: string, n: u64, report: ^runhost.Report) {
	f := (^Fake)(user)
	f.status_calls += 1
	if f.touch == n {
		f.stamps[n] += 1
		f.touch = 0
	}
	kind := f.kinds[n]
	#partial switch kind {
	case .Running:
		runhost.report_error(report, "busy")
		return
	case .Corrupt:
		runhost.report_error(report, "corrupt")
		return
	}
	report.kind = .View_Report
	report.view.used = 2
	#partial switch kind {
	case .Completed:
		report.view.has_terminal = true
		report.view.terminal.cause = .Succeeded
	case .Cancelled:
		report.view.has_terminal = true
		report.view.terminal.cause = .Cancelled
	case .Failed:
		report.view.has_terminal = true
		report.view.terminal.cause = .Timeout
	case .Terminal_None:
		report.view.has_terminal = true
	case .Waiting:
		report.view.has_pending = true
		report.view.pending_prompt_len = copy(report.view.pending_prompt[:], "why?")
	}
}

@(private = "file")
fake_cancel :: proc(user: rawptr, home: string, n: u64) -> Cancel_Code {
	f := (^Fake)(user)
	f.cancel_calls += 1
	f.cancelled = n
	return f.cancel_code
}

@(private = "file")
store_of :: proc(f: ^Fake) -> Store {
	return {user = f, numbers = fake_numbers, inspect = fake_inspect, stamp = fake_stamp, status = fake_status, cancel = fake_cancel}
}

@(private = "file")
fake_done :: proc(f: ^Fake) {
	delete(f.numbers)
	delete(f.kinds)
	delete(f.stamps)
}

@(private = "file")
add :: proc(f: ^Fake, n: u64, kind: Kind) -> bool {
	_, err := inject_at(&f.numbers, 0, n) // the caller adds in rising order
	if err != nil {return false}
	f.kinds[n] = kind
	return n in f.kinds
}

@(private = "file")
Read :: struct {
	status:  appmodel.Read_Status,
	data:    ^Data, // nil unless published
	problem: appmodel.Problem,
}

@(private = "file")
read :: proc(r: ^Reader, full := false) -> (out: Read) {
	draft := appmodel.Draft{allocator = context.temp_allocator}
	out.status = reader_read(r, full, nil, &draft, &out.problem)
	if out.status == .Published || out.status == .More {out.data = (^Data)(draft.data)}
	return
}

@(private = "file")
opened :: proc(t: ^testing.T, f: ^Fake) -> (^Reader, bool) {
	r, ok := reader_open(store_of(f), "/home", context.allocator)
	return r, testing.expect(t, ok && r != nil)
}

// The data of a read that must end as want with this many rows. Nothing of a
// snapshot may be touched before it.
@(private = "file")
must_read :: proc(t: ^testing.T, r: ^Reader, want: appmodel.Read_Status, rows: int, loc := #caller_location) -> (^Data, bool) {
	got := read(r)
	if !testing.expect_value(t, got.status, want, loc = loc) {return nil, false}
	if !testing.expect(t, got.data != nil, loc = loc) {return nil, false}
	if !testing.expect_value(t, len(got.data.rows), rows, loc = loc) {return nil, false}
	return got.data, true
}

@(test)
states :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	Case :: struct {
		kind:  Kind,
		state: runhome.State,
		cause: string,
	}
	cases := [?]Case {
		{.Unsafe, .Unreadable, ""},
		{.Not_Recorded, .Not_Recorded, ""},
		{.Running, .Running, ""},
		{.Corrupt, .Unreadable, ""},
		{.Completed, .Completed, "succeeded"},
		{.Cancelled, .Cancelled, "cancelled"},
		{.Failed, .Failed, "timeout"},
		{.Terminal_None, .Unreadable, ""},
		{.Waiting, .Waiting, ""},
		{.Nonterminal, .Nonterminal, ""},
	}
	for c, i in cases {
		if !testing.expect(t, add(&f, u64(i + 1), c.kind)) {return}
	}
	if !testing.expect(t, add(&f, 20, .Vanished)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got, listed := must_read(t, r, .Published, len(cases))
	if !listed {return}
	testing.expect_value(t, got.total, len(cases) + 1)
	testing.expect_value(t, got.active, 3)
	for &row in got.rows {
		if !testing.expect(t, row.number >= 1 && row.number <= u64(len(cases))) {return}
		c := cases[int(row.number) - 1]
		testing.expectf(t, row.state == c.state, "%v: %v", c.kind, row.state)
		testing.expect_value(t, string(row.cause[:row.cause_n]), c.cause)
		testing.expect_value(t, string(row.workflow[:row.workflow_n]), "daily")
		testing.expect_value(t, row.version, i64(3))
		testing.expect_value(t, string(row.question[:row.question_n]), "why?" if c.kind == .Waiting else "")
	}
}

@(test)
ended_read_once :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Completed)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	for _ in 0 ..< 10 {read(r)}
	testing.expect_value(t, f.status_calls, 1)
}

@(test)
running_probed_each_time :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Running)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	for _ in 0 ..< 10 {read(r)}
	testing.expect_value(t, f.status_calls, 10)
}

@(test)
idle_read_on_change :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Waiting)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	for _ in 0 ..< 10 {read(r)}
	testing.expect_value(t, f.status_calls, 1)
	f.stamps[1] = 8
	read(r)
	testing.expect_value(t, f.status_calls, 2)
	for _ in 0 ..< 3 {read(r)}
	testing.expect_value(t, f.status_calls, 2)
}

@(test)
no_journal_no_status :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Not_Recorded)) {return}
	if !testing.expect(t, add(&f, 2, .Unsafe)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	for _ in 0 ..< 10 {read(r)}
	testing.expect_value(t, f.status_calls, 0)
}

@(test)
batches :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	for n in u64(1) ..= 100 {
		if !testing.expect(t, add(&f, n, .Completed)) {return}
	}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	want_rows := [?]int{32, 64, 96, 100}
	for rows, i in want_rows {
		last := i == len(want_rows) - 1
		got, listed := must_read(t, r, .Published if last else .More, rows)
		if !listed {return}
		testing.expect_value(t, got.loading, !last)
		testing.expect_value(t, got.rows[0].number, u64(100))
	}
	testing.expect_value(t, f.status_calls, 100)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	// Forty running runs must not keep older ones from being read.
	for n in u64(101) ..= 140 {
		if !testing.expect(t, add(&f, n, .Running)) {return}
	}
	testing.expect_value(t, read(r).status, appmodel.Read_Status.More)
	_, listed := must_read(t, r, .Published, 140)
	testing.expect(t, listed)
}

@(test)
limit :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	for n in u64(1) ..= 300 {
		if !testing.expect(t, add(&f, n, .Completed)) {return}
	}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got: Read
	for _ in 0 ..< 20 {
		got = read(r)
		if got.status != .More {break}
	}
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	if !testing.expect(t, got.data != nil && len(got.data.rows) == MAX_RUNS) {return}
	testing.expect(t, !got.data.loading)
	testing.expect_value(t, got.data.total, 300)
	testing.expect_value(t, got.data.rows[255].number, u64(45))
}

@(test)
unchanged_not_published :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Completed)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Published)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.status_calls, 2) // a full read looks again
	f.kinds[1] = .Cancelled
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.Published)
}

@(test)
problems :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	Case :: struct {
		failure: runhome.Failure,
		text:    string,
	}
	cases := [?]Case {
		{{reason = .No_Home}, "HOME is not set."},
		{{reason = .Unsafe, why = {part = "runs", cause = .Mode}}, "The runs folder cannot be used: runs must be private (mode 0700)."},
		{{reason = .IO}, "The runs folder cannot be read."},
		{{reason = .Too_Many}, "There are too many runs."},
	}
	for &c in cases {
		f.failure = c.failure
		got := read(r)
		testing.expect_value(t, got.status, appmodel.Read_Status.Failed)
		testing.expect_value(t, appmodel.problem_text(&got.problem), c.text)
	}
}

// Records the size of every live allocation and counts a release or a resize
// that names another size or an unknown block.
@(private = "file")
Sized :: struct {
	backing: mem.Allocator,
	blocks:  [32]struct {
		at:   rawptr,
		size: int,
	},
	live:    int,
	bad:     int,
}

@(private = "file")
sized_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	s := (^Sized)(data)
	releases := old_memory != nil && (mode == .Free || mode == .Resize || mode == .Resize_Non_Zeroed)
	held := -1
	if releases {
		for block, i in s.blocks {
			if block.at == old_memory {held = i}
		}
		// A plain free names no size.
		if held < 0 || (old_size != 0 && old_size != s.blocks[held].size) {s.bad += 1}
	}
	out, err := s.backing.procedure(s.backing.data, mode, size, alignment, old_memory, old_size, loc)
	if err != nil {return out, err}
	if held >= 0 {
		s.blocks[held] = {}
		s.live -= 1
	}
	if raw_data(out) != nil && (mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed) {
		free := -1
		for block, i in s.blocks {
			if block.at == nil {free = i}
		}
		if free < 0 {
			s.bad += 1
		} else {
			s.blocks[free] = {raw_data(out), size}
			s.live += 1
		}
	}
	return out, err
}

// Reads until the round is complete, at most 16 calls.
@(private = "file")
complete_round :: proc(r: ^Reader, full := false) -> (got: Read, calls: int) {
	got = read(r, full)
	calls = 1
	for got.status == .More && calls < 16 {
		got = read(r)
		calls += 1
	}
	return
}

@(private = "file")
kept_numbers :: proc(t: ^testing.T, r: ^Reader, count: int, loc := #caller_location) -> bool {
	if !testing.expect_value(t, len(r.kept), count, loc = loc) {return false}
	for k, i in r.kept {
		if !testing.expect_value(t, k.row.number, u64(count - i), loc = loc) {return false}
	}
	return testing.expect_value(t, r.total, count, loc = loc)
}

// The listing lives in the scratch arena and is never released on its own, so
// no release can name a size that is not the block's.
@(test)
listing_is_released_with_its_arena :: proc(t: ^testing.T) {
	for count in ([?]int{1, 3, 33}) {
		f: Fake
		defer fake_done(&f)
		for n in 1 ..= count {
			if !testing.expect(t, add(&f, u64(n), .Completed)) {return}
		}
		// lifetime: memory outlives the reader, which closes with the block below.
		memory := Sized{backing = context.allocator}
		{
			r, ok := reader_open(store_of(&f), "/home", {sized_proc, &memory})
			if !testing.expect(t, ok) {return}
			defer reader_close(r)
			got, _ := complete_round(r)
			testing.expect_value(t, got.status, appmodel.Read_Status.Published)
			if !kept_numbers(t, r, count) {return}

			f.failure = {reason = .IO}
			failed := read(r, full = true)
			testing.expect_value(t, failed.status, appmodel.Read_Status.Failed)
			testing.expect(t, failed.data == nil)
			if !kept_numbers(t, r, count) {return}
			f.failure = {}

			stop: appservice.Signal
			appservice.signal_stop(&stop)
			draft := appmodel.Draft{allocator = context.temp_allocator}
			problem: appmodel.Problem
			testing.expect_value(t, reader_read(r, true, &stop, &draft, &problem), appmodel.Read_Status.Unchanged)
			if !kept_numbers(t, r, count) {return}

			got, _ = complete_round(r)
			testing.expect(t, got.status == .Published || got.status == .Unchanged)
			if !kept_numbers(t, r, count) {return}
		}
		testing.expect_value(t, memory.bad, 0)
		testing.expect_value(t, memory.live, 0)
	}
}

@(test)
round_lists_once :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	for n in u64(1) ..= MAX_RUNS {
		if !testing.expect(t, add(&f, n, .Completed)) {return}
	}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	got, calls := complete_round(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, calls, 8)
	testing.expect_value(t, f.numbers_calls, 1)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.numbers_calls, 2)
}

// An entry that vanished between the listing and the read is dealt with once
// and never shown.
@(test)
vanished_names_do_not_stall :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Completed)) {return}
	for n in u64(2) ..= 33 {
		if !testing.expect(t, add(&f, n, .Vanished)) {return}
	}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	_, first := must_read(t, r, .More, 0)
	if !first {return}
	got, listed := must_read(t, r, .Published, 1)
	if !listed {return}
	testing.expect_value(t, got.rows[0].number, u64(1))
	testing.expect_value(t, f.numbers_calls, 1)
}

@(test)
round_keeps_its_listing :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	for n in u64(1) ..= 40 {
		if !testing.expect(t, add(&f, n, .Completed)) {return}
	}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	_, first := must_read(t, r, .More, 32)
	if !first {return}
	// A run added in the middle of a round is seen by the next one.
	if !testing.expect(t, add(&f, 41, .Completed)) {return}
	_, rest := must_read(t, r, .Published, 40)
	if !rest {return}
	testing.expect_value(t, f.numbers_calls, 1)
	added, listed := must_read(t, r, .Published, 41)
	if !listed {return}
	testing.expect_value(t, added.rows[0].number, u64(41))
	testing.expect_value(t, f.numbers_calls, 2)
	// A full refresh lists again, also in the middle of a round.
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.More)
	testing.expect_value(t, read(r, full = true).status, appmodel.Read_Status.More)
	testing.expect_value(t, f.numbers_calls, 4)
	got, _ := complete_round(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, f.numbers_calls, 4)
	// A round whose listing failed is listed again.
	f.failure = {reason = .IO}
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Failed)
	f.failure = {}
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	testing.expect_value(t, f.numbers_calls, 6)
}

// One journal probe per row and round, also when the rows wait for a later
// batch. A cancelled run is read again in the round that had it already.
@(test)
changed_journals_probed_once :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	for n in u64(1) ..= MAX_RUNS {
		if !testing.expect(t, add(&f, n, .Waiting)) {return}
	}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	warm, _ := complete_round(r)
	if !testing.expect_value(t, warm.status, appmodel.Read_Status.Published) {return}
	for n in u64(1) ..= MAX_RUNS {f.stamps[n] = 1}
	f.status_calls, f.stamp_calls = 0, 0
	got, calls := complete_round(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, calls, 8)
	testing.expect_value(t, f.stamp_calls, MAX_RUNS)
	testing.expect_value(t, f.status_calls, MAX_RUNS)

	for n in u64(1) ..= MAX_RUNS {f.stamps[n] = 2}
	f.status_calls, f.stamp_calls = 0, 0
	testing.expect_value(t, read(r).status, appmodel.Read_Status.More)
	testing.expect_value(t, reader_act(r, {verb = VERB_CANCEL, key = MAX_RUNS}), u8(Cancel_Code.Requested))
	got, calls = complete_round(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, calls, 8)
	testing.expect_value(t, f.stamp_calls, MAX_RUNS + 1)
	testing.expect_value(t, f.status_calls, MAX_RUNS + 1)
}

@(test)
change_during_read_is_seen :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Waiting)) {return}
	r, ok := opened(t, &f)
	if !ok {return}
	defer reader_close(r)
	read(r)
	f.stamps[1] = 1
	f.touch = 1
	read(r)
	testing.expect_value(t, f.status_calls, 2)
	read(r)
	testing.expect_value(t, f.status_calls, 3)
	read(r)
	testing.expect_value(t, f.status_calls, 3)
}

// ---- the screen in a shell ---------------------------------------------------

@(private = "file")
Rig :: struct {
	hub:       ^appmodel.Hub,
	reader:    ^Reader,
	sh:        ^appshell.Shell,
	// Not zero: the read this many reads from now is refused its snapshot.
	refuse_in: int,
}

// A second section that only adds two active items to the badge.
@(private = "file")
OTHER :: appshell.Screen {
	title = "Other",
	source = {
		id = "other",
		open = proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {return nil, true},
		read = proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {return .Unchanged},
		close = proc(state: rawptr) {},
		visible_ms = 1000,
		hidden_ms = 1000,
	},
	create = proc(a: mem.Allocator) -> (rawptr, bool) {return nil, true},
	destroy = proc(state: rawptr, a: mem.Allocator) {},
	build = proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {},
	event = proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {return false},
	menu = proc(state: rawptr, v: ^appshell.View, m: ^appshell.Menu) {m.badge += 2},
}

// False with nothing left to close.
@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, f: ^Fake, second := false) -> bool {
	r^ = {}
	screens := [2]appshell.Screen{SCREEN, OTHER}
	sources := [2]appmodel.Source{SCREEN.source, OTHER.source}
	count := 2 if second else 1
	// No worker runs, so no source is opened; feed does its work.
	hub, made := appmodel.hub_create({}, sources[:count], context.allocator)
	if !testing.expect(t, made) {return false}
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create(screens[:count], hub, desk, context.allocator)
	if !testing.expect(t, ok) {
		appmodel.hub_destroy(hub)
		return false
	}
	reader, read_ok := opened(t, f)
	if !read_ok {
		appshell.shell_destroy(sh)
		appmodel.hub_destroy(hub)
		return false
	}
	r^ = {hub = hub, reader = reader, sh = sh}
	return true
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	reader_close(r.reader)
}

// Refuses every allocation.
@(private = "file")
refusing_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]u8, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

// One read of the worker, completed as the worker completes it, and one turn of
// the main thread. False with nothing read when the snapshot cannot be begun.
@(private = "file")
feed :: proc(r: ^Rig, full := false) -> (status: appmodel.Read_Status, ok: bool) {
	held := r.hub.allocator
	if r.refuse_in > 0 {
		r.refuse_in -= 1
		if r.refuse_in == 0 {r.hub.allocator = {procedure = refusing_proc}}
	}
	snapshot, draft, begun := appmodel.snapshot_begin(r.hub)
	r.hub.allocator = held
	if !begun {return .Unchanged, false}
	problem: appmodel.Problem
	status = reader_read(r.reader, full, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	turn(r)
	return status, true
}

@(private = "file")
fed :: proc(t: ^testing.T, r: ^Rig, want: appmodel.Read_Status, full := false, loc := #caller_location) -> bool {
	status, ok := feed(r, full)
	if !testing.expect(t, ok, loc = loc) {return false}
	return testing.expect_value(t, status, want, loc = loc)
}

// Rows made by hand, all in one state, published as a read of the runs.
@(private = "file")
publish_rows :: proc(r: ^Rig, state: runhome.State, numbers: []u64) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !ok {return false}
	data, made := appmodel.draft_new(&draft, Data)
	if !made {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
		return false
	}
	rows, err := make([]Row, len(numbers), draft.allocator)
	if err != nil || len(rows) != len(numbers) {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
		return false
	}
	for &row, i in rows {
		row.number, row.state = numbers[i], state
	}
	data^ = {rows = rows, total = len(numbers), active = len(numbers) if live(state) else 0}
	appmodel.read_complete(r.hub, 0, snapshot, draft, .Published, {})
	turn(r)
	return true
}

@(private = "file")
turn :: proc(r: ^Rig) {
	_ = appshell.shell_turn({phase = .Live}, r.sh)
}

@(private = "file")
draw :: proc(t: ^testing.T, r: ^Rig) {
	pixels, err := appshell.shell_capture(r.sh, 1380, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

@(private = "file")
press :: proc(r: ^Rig, x, y: f64) {
	appshell.shell_pointer(r.sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(r.sh, {kind = .Up, x = x, y = y})
}

@(private = "file")
state_of :: proc(r: ^Rig) -> ^Screen_State {
	return (^Screen_State)(r.sh.states[0])
}

@(private = "file")
drawn :: proc(r: ^Rig, text: string) -> bool {
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text {return true}
	}
	return false
}

// Row i covers y = 64 + 44 i to 108 + 44 i. "Cancel run" and "Keep running"
// cover x 1224 to 1364, "Yes, cancel" 1076 to 1216, all at y 796 to 828.
@(private = "file")
RIGHT_X :: 1294.0
@(private = "file")
LEFT_X :: 1146.0
@(private = "file")
BAR_Y :: 812.0

@(test)
selection_follows_run :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 2, .Completed)) {return}
	if !testing.expect(t, add(&f, 3, .Completed)) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	press(&r, 400, 130) // the second row: run 2
	testing.expect_value(t, state_of(&r).selected, u64(2))
	if !testing.expect(t, add(&f, 4, .Completed)) {return}
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	testing.expect_value(t, state_of(&r).selected, u64(2))
	testing.expect(t, drawn(&r, "Run 2: Completed"))
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_UP, modifiers = {.Function, .Numeric_Pad}})
	testing.expect_value(t, state_of(&r).selected, u64(3))
}

@(test)
cancel_flow :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 5, .Running)) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	press(&r, 400, 86)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Cancel run"))
	// A strip 16 points high has no whole button and so none at all.
	if !testing.expect(t, barcheck.draw(r.sh, 16)) {return}
	{
		kinds: [barcheck.MOST_BAR_TARGETS]u8
		n, fits := barcheck.bar_targets(r.sh, kinds[:])
		testing.expect(t, fits)
		for kind in kinds[:n] {testing.expect(t, kind != KIND_CANCEL, "a trigger on the strip")}
	}
	press(&r, RIGHT_X, 14)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Cancel run 5?"))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	testing.expect_value(t, barcheck.hidden(r.sh, r.hub, &state_of(&r).confirm.phase, "Yes, cancel"), "")
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	// A low window must not print the screen's other text across the question.
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, "Cancel run 5?", "Yes, cancel", "Keep running", {KIND_YES, KIND_KEEP}), "")
	testing.expect_value(t, f.cancel_calls, 0)
	// The bar check counts targets, not kinds: at 73 points a missing answer, one
	// expected twice or one not there is refused.
	texts := []string{"Cancel run 5?", "Yes, cancel", "Keep running"}
	testing.expect(t, barcheck.draw(r.sh, 73))
	kinds: [barcheck.MOST_BAR_TARGETS]u8
	n, fits := barcheck.bar_targets(r.sh, kinds[:])
	testing.expect(t, fits && n == 2)
	testing.expect(t, barcheck.one_each(kinds[:n], {KIND_YES, KIND_KEEP}))
	testing.expect(t, !barcheck.one_each({KIND_KEEP}, {KIND_YES, KIND_KEEP}), "Yes dropped")
	testing.expect(t, !barcheck.one_each({KIND_YES}, {KIND_YES, KIND_KEEP}), "Keep dropped")
	testing.expect(t, !barcheck.one_each({}, {KIND_YES, KIND_KEEP}), "both dropped")
	testing.expect(t, !barcheck.one_each({KIND_KEEP, KIND_KEEP}, {KIND_YES, KIND_KEEP}), "one kind twice")
	testing.expect(t, barcheck.alone(r.sh, texts, {KIND_YES, KIND_KEEP}))
	testing.expect(t, !barcheck.alone(r.sh, texts, {KIND_YES, KIND_KEEP, KIND_ROW}), "an answer not there")
	testing.expect(t, !barcheck.alone(r.sh, texts, {KIND_YES, KIND_KEEP, KIND_KEEP}), "an answer twice")
	testing.expect(t, barcheck.draw(r.sh, 840))
	// Keep still works while the question is hidden.
	testing.expect(t, barcheck.keep_narrow(r.sh))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, f.cancel_calls, 0)
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Cancel run 5?"))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, ok && action.verb == VERB_CANCEL && action.key == 5) {return}
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	turn(&r)
	draw(t, &r)
	testing.expect_value(t, f.cancel_calls, 1)
	testing.expect_value(t, f.cancelled, u64(5))
	testing.expect(t, drawn(&r, "Cancel requested. Run 5 stops after its current work."))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)

	orders := [?]bool{true, false}
	for reply_first in orders {
		cancel_result(t, .Completed, "Completed", "Run 5: Completed", reply_first)
		cancel_result(t, .Cancelled, "Cancelled", "Run 5: Cancelled", reply_first)
		cancel_result(t, .Failed, "Failed", "Run 5: Failed", reply_first)
	}
	cancel_selection(t, true)
	cancel_selection(t, false)
	cancel_diagnostic(t, .Unavailable, "Run 5 could not be reached. Try again.", "Run 5: Completed. Run 5 could not be reached. Try again.")
	cancel_diagnostic(t, .Failed, "Run 5 could not be cancelled. See: noko session show 5", "Run 5: Completed. Run 5 could not be cancelled. See: noko session show 5")
	cancel_queue_refusal(t)
}

@(private = "file")
CANCEL_SENT :: "Cancelling run 5…"
@(private = "file")
CANCEL_REQUESTED :: "Cancel requested. Run 5 stops after its current work."

@(private = "file")
select_run_five :: proc(t: ^testing.T, r: ^Rig) {
	draw(t, r)
	press(r, 400, 86)
	draw(t, r)
	testing.expect_value(t, state_of(r).selected, u64(5))
}

@(private = "file")
arm_run_five :: proc(t: ^testing.T, r: ^Rig) {
	select_run_five(t, r)
	press(r, RIGHT_X, BAR_Y)
	draw(t, r)
	testing.expect_value(t, state_of(r).confirm.phase, decide.Confirm_Phase.Ready)
}

@(private = "file")
begin_cancel_five :: proc(t: ^testing.T, r: ^Rig) -> (appmodel.Action, bool) {
	arm_run_five(t, r)
	press(r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, ok && action.verb == VERB_CANCEL && action.key == 5) {return {}, false}
	testing.expect(t, action.ticket != 0)
	testing.expect_value(t, state_of(r).confirm, decide.Confirm{.Sent, 5, action.ticket})
	testing.expect_value(t, r.hub.queued, 0)
	return action, true
}

@(private = "file")
no_cancel_target :: proc(t: ^testing.T, r: ^Rig) {
	testing.expect(t, !drawn(r, "Cancel run"))
	kinds: [barcheck.MOST_BAR_TARGETS]u8
	n, fits := barcheck.bar_targets(r.sh, kinds[:])
	testing.expect(t, fits)
	for kind in kinds[:n] {testing.expect(t, kind != KIND_CANCEL)}
}

@(private = "file")
terminal_cancel_frame :: proc(t: ^testing.T, r: ^Rig, f: ^Fake, title, bar: string) {
	draw(t, r)
	testing.expect(t, drawn(r, title), title)
	testing.expect(t, drawn(r, bar), bar)
	testing.expect(t, !drawn(r, CANCEL_SENT), "terminal frame still says cancelling")
	testing.expect(t, !drawn(r, CANCEL_REQUESTED), "terminal frame still says requested")
	no_cancel_target(t, r)
	press(r, RIGHT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.cancel_calls, 1)
	testing.expect_value(t, f.cancelled, u64(5))
}

@(private = "file")
cancel_result :: proc(t: ^testing.T, kind: Kind, title, bar: string, reply_first: bool) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 5, .Running)) {return}
	{
		r: Rig
		if !rig_open(t, &r, &f) {return}
		defer rig_close(&r)
		if !fed(t, &r, .Published) {return}
		action, begun := begin_cancel_five(t, &r)
		if !begun {return}
		code := reader_act(r.reader, action)
		testing.expect_value(t, code, u8(Cancel_Code.Requested))
		draw(t, &r)
		testing.expect(t, drawn(&r, CANCEL_SENT))
		no_cancel_target(t, &r)
		if reply_first {
			appmodel.hub_finish_action(r.hub, action, code)
			turn(&r)
			draw(t, &r)
			testing.expect(t, drawn(&r, CANCEL_REQUESTED))
			if !fed(t, &r, .Unchanged, true) {return}
			draw(t, &r)
			testing.expect(t, drawn(&r, CANCEL_REQUESTED))
		}
		f.kinds[5] = kind
		if !fed(t, &r, .Published) {return}
		terminal_cancel_frame(t, &r, &f, title, bar)
		if !reply_first {
			testing.expect_value(t, state_of(&r).confirm, decide.Confirm{.Sent, 5, action.ticket})
			appmodel.hub_finish_action(r.hub, action, code)
			turn(&r)
			terminal_cancel_frame(t, &r, &f, title, bar)
		}
		testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
		if !fed(t, &r, .Unchanged, true) {return}
		terminal_cancel_frame(t, &r, &f, title, bar)
	}
	reopened: Rig
	if !rig_open(t, &reopened, &f) {return}
	defer rig_close(&reopened)
	if !fed(t, &reopened, .Published) {return}
	select_run_five(t, &reopened)
	terminal_cancel_frame(t, &reopened, &f, title, bar)
}

@(private = "file")
other_run_frame :: proc(t: ^testing.T, r: ^Rig) {
	draw(t, r)
	testing.expect_value(t, state_of(r).selected, u64(4))
	testing.expect(t, drawn(r, "Run 4: Running"), "run 4 should show its own status")
	testing.expect(t, !drawn(r, CANCEL_SENT), "run 4 still says cancelling run 5")
	testing.expect(t, !drawn(r, CANCEL_REQUESTED), "run 4 still shows the request for run 5")
}

@(private = "file")
cancel_selection :: proc(t: ^testing.T, move_while_sent: bool) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 4, .Running)) || !testing.expect(t, add(&f, 5, .Running)) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !fed(t, &r, .Published) {return}
	action, begun := begin_cancel_five(t, &r)
	if !begun {return}
	code := reader_act(r.reader, action)
	testing.expect_value(t, code, u8(Cancel_Code.Requested))
	draw(t, &r)
	testing.expect(t, drawn(&r, CANCEL_SENT))
	if move_while_sent {
		press(&r, 400, 130)
		other_run_frame(t, &r)
		no_cancel_target(t, &r)
		press(&r, RIGHT_X, BAR_Y)
		testing.expect_value(t, r.hub.queued, 0)
	}
	view := appshell.View{shell = r.sh, section = 0}
	_ = screen_event(state_of(&r), &view, {kind = .Outcome, outcome = {ticket = action.ticket + 1, key = 5, code = code}})
	testing.expect_value(t, state_of(&r).confirm, decide.Confirm{.Sent, 5, action.ticket})
	appmodel.hub_finish_action(r.hub, action, code)
	turn(&r)
	if !move_while_sent {
		draw(t, &r)
		testing.expect(t, drawn(&r, CANCEL_REQUESTED))
		press(&r, 400, 130)
	}
	other_run_frame(t, &r)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.cancel_calls, 1)
	testing.expect_value(t, f.cancelled, u64(5))
}

@(private = "file")
cancel_diagnostic :: proc(t: ^testing.T, outcome: Cancel_Code, note, terminal_bar: string) {
	f := Fake{cancel_code = outcome}
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 5, .Running)) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !fed(t, &r, .Published) {return}
	action, begun := begin_cancel_five(t, &r)
	if !begun {return}
	code := reader_act(r.reader, action)
	testing.expect_value(t, code, u8(outcome))
	appmodel.hub_finish_action(r.hub, action, code)
	turn(&r)
	draw(t, &r)
	testing.expect(t, drawn(&r, note), note)
	testing.expect(t, drawn(&r, "Cancel run"))
	f.kinds[5] = .Completed
	if !fed(t, &r, .Published) {return}
	terminal_cancel_frame(t, &r, &f, "Completed", terminal_bar)
}

@(private = "file")
cancel_queue_refusal :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 5, .Running)) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !fed(t, &r, .Published) {return}
	arm_run_five(t, &r)
	r.hub.room = 0
	press(&r, LEFT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Too many requests are waiting. Try again."))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.cancel_calls, 0)
}

@(test)
double_click_is_safe :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 5, .Running)) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	press(&r, 400, 86)
	draw(t, &r)
	// Two clicks before anything is drawn.
	press(&r, RIGHT_X, BAR_Y)
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	// The same place now keeps the run.
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Cancel run 5?"))
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.cancel_calls, 0)
}

@(test)
failed_reads_are_told :: proc(t: ^testing.T) {
	PROBLEM :: "The runs folder cannot be read."
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Completed)) {return}
	if !testing.expect(t, add(&f, 2, .Completed)) {return}
	f.failure = {reason = .IO}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	health := &r.sh.model.health[0]

	if !fed(t, &r, .Failed) {return}
	draw(t, &r)
	testing.expect(t, health.failed)
	testing.expect_value(t, appmodel.problem_text(&health.problem), PROBLEM)
	testing.expect(t, r.sh.model.current[0] == nil)
	testing.expect(t, drawn(&r, PROBLEM) && !drawn(&r, "Loading runs…"))

	f.failure = {}
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	testing.expect(t, !health.failed && !drawn(&r, PROBLEM))
	held := r.sh.model.current[0]
	if !testing.expect(t, held != nil) {return}
	revision := held.revision

	// A later failure keeps the rows on screen.
	f.failure = {reason = .IO}
	if !fed(t, &r, .Failed) {return}
	draw(t, &r)
	testing.expect(t, health.failed)
	testing.expect(t, r.sh.model.current[0] == held && held.revision == revision)
	testing.expect(t, drawn(&r, PROBLEM) && drawn(&r, "2"))

	// The same rows again publish nothing and still clear the warning.
	f.failure = {}
	if !fed(t, &r, .Unchanged) {return}
	draw(t, &r)
	testing.expect(t, !health.failed)
	testing.expect(t, r.sh.model.current[0] == held && held.revision == revision)
	testing.expect(t, !drawn(&r, PROBLEM) && drawn(&r, "2"))
}

@(test)
refused_setup_stops :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Completed)) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	r.refuse_in = 1
	_, begun := feed(&r)
	testing.expect(t, !begun)
	testing.expect_value(t, f.status_calls, 0)
	testing.expect(t, r.hub.pending[0] == nil && r.sh.model.current[0] == nil)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, r.hub.running, 0)
	testing.expect_value(t, r.hub.outcome_count, 0)
}

@(private = "file")
title_of :: proc(r: ^Rig) -> string {
	return string(r.sh.candidate.title[:r.sh.candidate.title_n])
}

// The only live run is the oldest of 33, so the first batch does not have it.
// While rows are being read again the count includes what was retained, so it
// can also fall when the round completes.
@(test)
partial_counts_are_marked :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, add(&f, 1, .Running)) {return}
	for n in u64(2) ..= 33 {
		if !testing.expect(t, add(&f, n, .Completed)) {return}
	}
	r: Rig
	if !rig_open(t, &r, &f, second = true) {return}
	defer rig_close(&r)

	if !fed(t, &r, .More) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "0+ active, 33 in total, still reading"))
	testing.expect_value(t, title_of(&r), "Noko 2+") // two of them are the other screen's

	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "1 active, 33 in total"))
	testing.expect_value(t, title_of(&r), "Noko 3")
	testing.expect_value(t, r.sh.candidate.count, 1)
	testing.expect_value(t, r.sh.candidate.rows[0].key, u64(1))

	// A refresh keeps the rows and counts them as incomplete. Run 1 has ended
	// by now, which the first batch does not know yet.
	f.kinds[1] = .Completed
	if !fed(t, &r, .More, full = true) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "1+ active, 33 in total, still reading"))
	testing.expect_value(t, title_of(&r), "Noko 3+")
	if !fed(t, &r, .Published) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "0 active, 33 in total"))
	testing.expect_value(t, title_of(&r), "Noko 2")
}

@(private = "file")
arrow :: proc(r: ^Rig, code: u16) {
	appshell.shell_key(r.sh, {kind = .Down, key_code = code, modifiers = {.Function, .Numeric_Pad}})
}

// The remembered row follows the run through publications. Numbers are chosen
// by hand; the rows are 44 high below a header of 64.
@(test)
index_follows_rows :: proc(t: ^testing.T) {
	arrow_at_an_end_redraws(t)
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_rows(&r, .Running, {3, 2, 1})) {return}
	draw(t, &r)
	press(&r, 400, 130) // the second row: run 2
	s := state_of(&r)
	draw(t, &r)
	testing.expect_value(t, s.selected, u64(2))
	testing.expect_value(t, s.place.at, 1)

	if !testing.expect(t, publish_rows(&r, .Running, {4, 3, 2, 1})) {return}
	draw(t, &r)
	testing.expect_value(t, s.place.at, 2)
	testing.expect(t, drawn(&r, "Cancel run"))

	if !testing.expect(t, publish_rows(&r, .Running, {4, 3, 1})) {return}
	draw(t, &r)
	testing.expect_value(t, s.place.at, -1)
	testing.expect(t, !drawn(&r, "Cancel run"))

	if !testing.expect(t, publish_rows(&r, .Running, {2, 1})) {return}
	draw(t, &r)
	testing.expect_value(t, s.place.at, 0)
	testing.expect(t, drawn(&r, "Cancel run"))

	view := appshell.View{shell = r.sh, section = 0, area = {200, 0, 1180, 840}, theme = &r.sh.theme}
	SCREEN.event(r.sh.states[0], &view, {kind = .Open_Key, open = 1})
	testing.expect_value(t, s.selected, u64(1))
	testing.expect_value(t, s.place.at, 1)

	// An arrow after a replacement steps from where the run is now.
	if !testing.expect(t, publish_rows(&r, .Running, {5, 1, 4})) {return}
	arrow(&r, window.KEY_DOWN)
	testing.expect_value(t, s.selected, u64(4))
	testing.expect_value(t, s.place.at, 2)

	// A number above the target limit is found and reached, without a button.
	large := appshell.MAX_TARGET_KEY + 1
	if !testing.expect(t, publish_rows(&r, .Running, {large, 4})) {return}
	arrow(&r, window.KEY_UP)
	draw(t, &r)
	testing.expect_value(t, s.selected, large)
	testing.expect_value(t, s.place.at, 0)
	testing.expect(t, !drawn(&r, "Cancel run"))
}

@(private = "file")
SAMPLES :: 5

// Rows drawn or compared after each input, with the selection at one end. The
// list is 840 - 64 - 56 = 720 high: 17 rows meet it at every offset used here.
@(private = "file")
work_of :: proc(t: ^testing.T, count: int, last: bool) -> (out: [SAMPLES]int, ok: bool) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	numbers, err := make([]u64, count, context.temp_allocator)
	if !testing.expect(t, err == nil && len(numbers) == count) {return}
	for &n, i in numbers {n = u64(count - i)}
	if !testing.expect(t, publish_rows(&r, .Running, numbers)) {return}
	s := state_of(&r)
	s.selected = numbers[count - 1 if last else 0]
	if last {s.list.offset = 1 << 40}
	draw(t, &r) // the one search for the selection
	away, back: u16 = window.KEY_DOWN, window.KEY_UP
	if last {away, back = back, away}

	sample :: proc(t: ^testing.T, r: ^Rig, out: ^[SAMPLES]int, at: int) {
		r.sh.dirty = true
		draw(t, r)
		s := state_of(r)
		out[at], s.visits = s.visits, 0
	}
	s.visits = 0
	sample(t, &r, &out, 0)
	appshell.shell_scroll(r.sh, {x = 600, y = 300, dy = -90, precise = true})
	sample(t, &r, &out, 1)
	appshell.shell_scroll(r.sh, {x = 600, y = 300, dy = 90, precise = true})
	sample(t, &r, &out, 2)
	arrow(&r, away)
	sample(t, &r, &out, 3)
	arrow(&r, back)
	sample(t, &r, &out, 4)
	return out, true
}

// A frame, a scroll step and an arrow cost the rows on screen, not the runs.
@(test)
work_follows_view :: proc(t: ^testing.T) {
	for last in ([?]bool{false, true}) {
		small, small_ok := work_of(t, 100, last)
		large, large_ok := work_of(t, MAX_RUNS, last)
		if !testing.expect(t, small_ok && large_ok) {return}
		testing.expect_value(t, large, small)
		testing.expect_value(t, large, [SAMPLES]int{17, 17, 17, 17, 17})
	}
}

// An arrow at an end of the list brings its row back into view without moving
// the selection, so it has to redraw. 100 rows of 44 in a list 720 high: the
// offset of the last row is 4400 - 720 = 3680.
@(private = "file")
arrow_at_an_end_redraws :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	numbers: [100]u64
	for &n, i in numbers {n = u64(100 - i)}
	if !testing.expect(t, publish_rows(&r, .Running, numbers[:])) {return}
	draw(t, &r)
	s := state_of(&r)
	for last in ([2]bool{false, true}) {
		code: u16 = window.KEY_DOWN if last else window.KEY_UP
		near := i64(3680 * 64) if last else 0
		far := i64(0) if last else i64(3680 * 64)
		for _ in 0 ..< len(numbers) {arrow(&r, code)}
		appshell.shell_scroll(r.sh, {x = 600, y = 300, dy = 100000 if last else -100000, precise = true})
		draw(t, &r)
		testing.expect(t, !r.sh.dirty)
		testing.expect_value(t, s.list.offset, far)
		selected := s.selected
		index := len(numbers) - 1 if last else 0
		key := numbers[index]
		label := fmt.tprintf("%d", key)
		testing.expect_value(t, selected, key)
		endpoint_frame(t, &r, KIND_ROW, key, label, index, far, false)
		arrow(&r, code)
		testing.expect(t, r.sh.dirty)
		testing.expect_value(t, s.selected, selected)
		testing.expect_value(t, s.list.offset, near)
		draw(t, &r)
		endpoint_frame(t, &r, KIND_ROW, key, label, index, near, true)
		arrow(&r, code)
		testing.expect(t, !r.sh.dirty)
	}
}

// Check the committed frame against the viewport, fixture row and expected offset.
@(private = "file")
endpoint_frame :: proc(t: ^testing.T, r: ^Rig, kind: u8, key: u64, text: string, index: int, offset: i64, visible: bool) {
	left, top, right, bottom := f64(200), f64(64), f64(1380), f64(784)
	y := top + f64(index * 44) - f64(offset) / 64
	targets := 0
	for command in ui.window_commands(&r.sh.scene) {
		id := u64(command.id)
		if command.kind != .Target || u8(id >> 56) != kind || id & appshell.MAX_TARGET_KEY != key {continue}
		targets += 1
		if !visible {continue}
		rect, clip := command.rect, command.clip.b
		actual := [4]f64{
			max(left, f64(rect.left), f64(clip.x0)),
			max(top, f64(rect.top), f64(clip.y0)),
			min(right, f64(rect.left + rect.width), f64(clip.x1)),
			min(bottom, f64(rect.top + rect.height), f64(clip.y1)),
		}
		testing.expect(t, !command.clip.empty, "endpoint target clip is empty")
		testing.expect_value(t, actual, [4]f64{left, y, right, y + 44})
	}
	testing.expectf(t, targets == (1 if visible else 0), "endpoint %s has %d targets, visible: %v", text, targets, visible)
	if !visible {return}
	testing.expect(t, y == top if index == 0 else y + 44 == bottom)
	labels := 0
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text && label.baseline.x == left + 24 && label.baseline.y == y + 27 {labels += 1}
	}
	testing.expectf(t, labels == 1, "endpoint %s row label drawn %d times", text, labels)
}
