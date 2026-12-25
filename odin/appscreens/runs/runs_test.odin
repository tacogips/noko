#+test
#+build darwin
package runs_screen

import "core:mem"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import barcheck "../../appshell/barcheck"
import decide "../../appshell/decide"
import runhome "../../runhome"
import runhost "../../runhost"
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
}

@(private = "file")
fake_numbers :: proc(user: rawptr, home: string, a: mem.Allocator) -> ([]u64, runhome.Failure) {
	f := (^Fake)(user)
	if f.failure.reason != .None {return nil, f.failure}
	out := make([]u64, len(f.numbers), a)
	copy(out, f.numbers[:])
	return out, {}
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
	return {inode = n, size = (^Fake)(user).stamps[n]}
}

@(private = "file")
fake_status :: proc(user: rawptr, home: string, n: u64, report: ^runhost.Report) {
	f := (^Fake)(user)
	f.status_calls += 1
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
	return .Requested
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
add :: proc(f: ^Fake, n: u64, kind: Kind) {
	inject_at(&f.numbers, 0, n) // the caller adds in rising order
	f.kinds[n] = kind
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
opened :: proc(t: ^testing.T, f: ^Fake) -> ^Reader {
	r, ok := reader_open(store_of(f), "/home", context.allocator)
	testing.expect(t, ok)
	return r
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
		add(&f, u64(i + 1), c.kind)
	}
	add(&f, 20, .Vanished)
	r := opened(t, &f)
	defer reader_close(r)
	got := read(r)
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, len(got.data.rows), len(cases))
	testing.expect_value(t, got.data.total, len(cases) + 1)
	testing.expect_value(t, got.data.active, 3)
	for &row in got.data.rows {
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
	add(&f, 1, .Completed)
	r := opened(t, &f)
	defer reader_close(r)
	for _ in 0 ..< 10 {read(r)}
	testing.expect_value(t, f.status_calls, 1)
}

@(test)
running_probed_each_time :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	add(&f, 1, .Running)
	r := opened(t, &f)
	defer reader_close(r)
	for _ in 0 ..< 10 {read(r)}
	testing.expect_value(t, f.status_calls, 10)
}

@(test)
idle_read_on_change :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	add(&f, 1, .Waiting)
	r := opened(t, &f)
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
	add(&f, 1, .Not_Recorded)
	add(&f, 2, .Unsafe)
	r := opened(t, &f)
	defer reader_close(r)
	for _ in 0 ..< 10 {read(r)}
	testing.expect_value(t, f.status_calls, 0)
}

@(test)
batches :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	for n in u64(1) ..= 100 {add(&f, n, .Completed)}
	r := opened(t, &f)
	defer reader_close(r)
	want_rows := [?]int{32, 64, 96, 100}
	for rows, i in want_rows {
		got := read(r)
		last := i == len(want_rows) - 1
		testing.expect_value(t, got.status, appmodel.Read_Status.Published if last else appmodel.Read_Status.More)
		testing.expect_value(t, len(got.data.rows), rows)
		testing.expect_value(t, got.data.loading, !last)
		testing.expect_value(t, got.data.rows[0].number, u64(100))
	}
	testing.expect_value(t, f.status_calls, 100)
	testing.expect_value(t, read(r).status, appmodel.Read_Status.Unchanged)
	// Forty running runs must not keep older ones from being read.
	for n in u64(101) ..= 140 {add(&f, n, .Running)}
	first := read(r)
	testing.expect_value(t, first.status, appmodel.Read_Status.More)
	second := read(r)
	testing.expect_value(t, second.status, appmodel.Read_Status.Published)
	testing.expect_value(t, len(second.data.rows), 140)
}

@(test)
limit :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	for n in u64(1) ..= 300 {add(&f, n, .Completed)}
	r := opened(t, &f)
	defer reader_close(r)
	got: Read
	for _ in 0 ..< 20 {
		got = read(r)
		if got.status != .More {break}
	}
	testing.expect_value(t, got.status, appmodel.Read_Status.Published)
	testing.expect_value(t, len(got.data.rows), 256)
	testing.expect_value(t, got.data.total, 300)
	testing.expect_value(t, got.data.rows[255].number, u64(45))
}

@(test)
unchanged_not_published :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	add(&f, 1, .Completed)
	r := opened(t, &f)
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
	r := opened(t, &f)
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

// ---- the screen in a shell ---------------------------------------------------

@(private = "file")
Rig :: struct {
	hub:    ^appmodel.Hub,
	reader: ^Reader,
	sh:     ^appshell.Shell,
}

@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, f: ^Fake) {
	// No worker runs, so the source is never opened; feed does its work.
	hub, made := appmodel.hub_create({}, []appmodel.Source{SCREEN.source}, context.allocator)
	testing.expect(t, made)
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{SCREEN}, hub, desk, context.allocator)
	testing.expect(t, ok)
	r.hub, r.sh = hub, sh
	r.reader = opened(t, f)
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	reader_close(r.reader)
}

// What the worker and one turn of the main thread do.
@(private = "file")
feed :: proc(t: ^testing.T, r: ^Rig) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	problem: appmodel.Problem
	status := reader_read(r.reader, false, nil, &draft, &problem)
	if status == .Published || status == .More {
		appmodel.hub_publish(r.hub, 0, snapshot, draft)
	} else {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
	}
	turn(r)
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

// 580 points wide: 36 points are left for a question beside the two buttons.
// Keep then covers x 424 to 564 and Yes would cover 276 to 416.
@(private = "file")
NARROW_RIGHT_X :: 494.0
@(private = "file")
NARROW_LEFT_X :: 346.0

@(private = "file")
draw_narrow :: proc(t: ^testing.T, r: ^Rig) {
	pixels, err := appshell.shell_capture(r.sh, 580, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

// With the confirmation Ready: nothing is posted while the question is not on
// screen whole, by Return or by a Yes left over from the earlier frame.
@(private = "file")
refuses_hidden_prompt :: proc(t: ^testing.T, r: ^Rig, yes: string) {
	// A frame that was not replaced yet: the old Yes is still in the scene.
	r.sh.dirty = true
	press(r, LEFT_X, BAR_Y)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	draw_narrow(t, r)
	testing.expect(t, drawn(r, "Widen the window to confirm."))
	testing.expect(t, !drawn(r, yes))
	press(r, NARROW_LEFT_X, BAR_Y)
	press(r, LEFT_X, BAR_Y)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_RETURN})
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, state_of(r).confirm.phase, decide.Confirm_Phase.Ready)
	draw(t, r)
	testing.expect(t, drawn(r, yes))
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
	add(&f, 2, .Completed)
	add(&f, 3, .Completed)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	press(&r, 400, 130) // the second row: run 2
	testing.expect_value(t, state_of(&r).selected, u64(2))
	add(&f, 4, .Completed)
	feed(t, &r)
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
	add(&f, 5, .Running)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	press(&r, 400, 86)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Cancel run"))
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Cancel run 5?"))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	refuses_hidden_prompt(t, &r, "Yes, cancel")
	// A low window must not print the screen's other text across the question.
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, "Cancel run 5?", "Yes, cancel", "Keep running", {KIND_YES, KIND_KEEP}), "")
	testing.expect_value(t, f.cancel_calls, 0)
	// Keep still works while the question is hidden.
	draw_narrow(t, &r)
	press(&r, NARROW_RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, f.cancel_calls, 0)
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Cancel run 5?"))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok && action.verb == VERB_CANCEL && action.key == 5)
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	turn(&r)
	draw(t, &r)
	testing.expect_value(t, f.cancel_calls, 1)
	testing.expect_value(t, f.cancelled, u64(5))
	testing.expect(t, drawn(&r, "Cancel requested. Run 5 stops after its current work."))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
}

@(test)
double_click_is_safe :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	add(&f, 5, .Running)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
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
