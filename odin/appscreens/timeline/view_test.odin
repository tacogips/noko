#+test
#+build darwin
package timeline_screen

import runhost "../../runhost"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import runhome "../../runhome"
import runs_screen "../runs"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

// The screen in a shell next to the Runs screen. No worker runs: snapshots are
// published by hand and actions are finished by hand.
@(private = "file")
Rig :: struct {
	hub:    ^appmodel.Hub,
	reader: ^Reader,
	sh:     ^appshell.Shell,
}

@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, f: ^Fake) {
	hub, made := appmodel.hub_create({}, []appmodel.Source{runs_screen.SCREEN.source, SCREEN.source}, context.allocator)
	testing.expect(t, made)
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{runs_screen.SCREEN, SCREEN}, hub, desk, context.allocator)
	testing.expect(t, ok)
	r.hub, r.sh = hub, sh
	r.reader = fake_opened(t, f)
	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
}

@(private = "file")
rig_close :: proc(r: ^Rig) {
	appshell.shell_destroy(r.sh)
	appmodel.hub_destroy(r.hub)
	reader_close(r.reader)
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

// Newest first, all of workflow daily v3.
@(private = "file")
publish_runs :: proc(t: ^testing.T, r: ^Rig, state: runhome.State, numbers: ..u64) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	data, made := appmodel.draft_new(&draft, runs_screen.Data)
	testing.expect(t, made)
	rows := make([]runs_screen.Row, len(numbers), draft.allocator)
	for &row, i in rows {
		row.number, row.state, row.version = numbers[i], state, 3
		row.workflow_n = copy(row.workflow[:], "daily")
	}
	data^ = {rows = rows, total = len(numbers)}
	appmodel.hub_publish(r.hub, 0, snapshot, draft)
	turn(r)
}

// What the worker does for the Timeline source, and one turn of the main thread.
@(private = "file")
feed :: proc(t: ^testing.T, r: ^Rig) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	problem: appmodel.Problem
	if reader_read(r.reader, false, nil, &draft, &problem) == .Published {
		appmodel.hub_publish(r.hub, 1, snapshot, draft)
	} else {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
	}
	turn(r)
}

// Feeds the reader what the screen would have asked for.
@(private = "file")
show :: proc(t: ^testing.T, r: ^Rig, run, attempt: u64) {
	state_of(r).run, state_of(r).attempt = run, attempt
	r.sh.dirty = true
	fake_show(t, r.reader, run, attempt)
	feed(t, r)
}

@(private = "file")
finish :: proc(t: ^testing.T, r: ^Rig) -> (key: u64) {
	action, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok && action.verb == VERB_SHOW)
	appmodel.hub_finish_action(r.hub, action, reader_act(r.reader, action))
	turn(r)
	return action.key
}

@(private = "file")
press :: proc(r: ^Rig, x, y: f64) {
	appshell.shell_pointer(r.sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(r.sh, {kind = .Up, x = x, y = y})
}

@(private = "file")
state_of :: proc(r: ^Rig) -> ^Screen_State {
	return (^Screen_State)(r.sh.states[1])
}

@(private = "file")
drawn :: proc(r: ^Rig, text: string) -> bool {
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if label.text == text {return true}
	}
	return false
}

@(private = "file")
step_targets :: proc(r: ^Rig) -> (n: int) {
	for c in ui.window_commands(&r.sh.scene) {
		if c.kind == .Target && u64(c.id) >> 56 == u64(KIND_STEP) {n += 1}
	}
	return
}

// Row i of the run list covers y = 64 + 44 i to 108 + 44 i from x = 200 to 440.
@(test)
follows_selection :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	{
		r: Rig
		rig_open(t, &r, &f)
		defer rig_close(&r)
		publish_runs(t, &r, .Completed, 2, 1)
		draw(t, &r)
		press(&r, 300, 130) // run 1
		draw(t, &r)
		testing.expect_value(t, state_of(&r).run, u64(1))
		testing.expect_value(t, r.hub.queued, 0)
		feed(t, &r) // the empty snapshot
		testing.expect_value(t, r.hub.queued, 1)
		draw(t, &r)
		testing.expect_value(t, r.hub.queued, 1)
		want, _ := show_key(1, 0)
		testing.expect_value(t, finish(t, &r), want)
		draw(t, &r)
		testing.expect_value(t, r.hub.queued, 0)
		press(&r, 300, 86) // run 2
		draw(t, &r)
		testing.expect_value(t, r.hub.queued, 1)
		want, _ = show_key(2, 0)
		testing.expect_value(t, finish(t, &r), want)
		draw(t, &r)
		appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_1, modifiers = {.Command}})
		testing.expect_value(t, r.hub.queued, 1)
		testing.expect_value(t, finish(t, &r), u64(0))
		testing.expect_value(t, r.hub.queued, 0)
	}
	// Without a click the newest run is followed.
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	publish_runs(t, &r, .Completed, 2, 1)
	draw(t, &r)
	feed(t, &r)
	testing.expect_value(t, r.hub.queued, 1)
	want, _ := show_key(2, 0)
	testing.expect_value(t, finish(t, &r), want)
}

@(test)
data_of_other_run :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	fake_history(&f, 1, "answer")
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	publish_runs(t, &r, .Completed, 2, 1)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).run, u64(2))
	fake_show(t, r.reader, 1, 0)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Loading run 2…"))
	testing.expect_value(t, step_targets(&r), 0)
	testing.expect(t, !drawn(&r, "2 steps · 3.0 s"))
}

@(private = "file")
expect_text :: proc(t: ^testing.T, r: ^Rig, text: string, loc := #caller_location) {
	draw(t, r)
	testing.expectf(t, drawn(r, text), "not drawn: %s", text, loc = loc)
}

@(test)
texts :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	{
		r: Rig
		rig_open(t, &r, &f)
		defer rig_close(&r)
		publish_runs(t, &r, .Completed)
		expect_text(t, &r, "No runs yet. Start one with: noko run <workflow>")
	}
	run := fake_history(&f, 1, "answer")
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	publish_runs(t, &r, .Completed, 3, 1)
	draw(t, &r)
	expect_text(t, &r, "Loading run 3…")
	show(t, &r, 3, 0) // no journal
	expect_text(t, &r, "This run has not written its first event yet.")
	show(t, &r, 1, 0)
	expect_text(t, &r, "Select a step to see its output.")
	testing.expect(t, drawn(&r, "Run 1 · daily v3 · Completed"))
	testing.expect(t, drawn(&r, "2 steps · 3.0 s"))
	state_of(&r).attempt, r.sh.dirty = 2, true
	expect_text(t, &r, "Loading output…")
	show(t, &r, 1, 2)
	expect_text(t, &r, "answer")
	show(t, &r, 1, 1)
	expect_text(t, &r, "The output of this step is not stored.")

	name_of := proc(run: ^Fake_Run) -> [66]u8 {
		return runhost.result_name(fake_key(1, 2, 2), run.records[len(run.records) - 1].closed[0].output)
	}
	name := name_of(run)
	fake_put(&f, string(name[:]), transmute([]u8)string("other!"))
	run.stamp += 1
	state_of(&r).attempt = 2
	fake_show(t, r.reader, 1, 2)
	_ = reader_read_full(t, &r)
	expect_text(t, &r, "The stored output does not match the run and is not shown.")
	f.file_state = .Failed
	_ = reader_read_full(t, &r)
	expect_text(t, &r, "The output cannot be read.")
	f.file_state = .Read

	// An open run whose process is gone.
	other: Fake
	defer fake_done(&other)
	fake_history(&other, 1, "answer", ended = false)
	held: Rig
	rig_open(t, &held, &other)
	defer rig_close(&held)
	publish_runs(t, &held, .Nonterminal, 1)
	draw(t, &held)
	show(t, &held, 1, 2)
	expect_text(t, &held, "This step has not finished.")
	testing.expect(t, drawn(&held, "Run 1 · daily v3 · Nonterminal · not running"))

	// Replaced attempts that are no longer kept.
	snapshot, draft, ok := appmodel.snapshot_begin(held.hub)
	testing.expect(t, ok)
	data, made := appmodel.draft_new(&draft, Data)
	testing.expect(t, made)
	data^ = {run = 1, recorded = true, omitted = 12}
	appmodel.hub_publish(held.hub, 1, snapshot, draft)
	turn(&held)
	expect_text(t, &held, "12 replaced attempts are not shown.")
}

// A full read, as after a refresh.
@(private = "file")
reader_read_full :: proc(t: ^testing.T, r: ^Rig) -> appmodel.Read_Status {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	problem: appmodel.Problem
	status := reader_read(r.reader, true, nil, &draft, &problem)
	if status == .Published {
		appmodel.hub_publish(r.hub, 1, snapshot, draft)
	} else {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
	}
	turn(r)
	return status
}

@(test)
keyboard :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	fake_history(&f, 30, "answer")
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	numbers: [30]u64
	for &n, i in numbers {n = u64(30 - i)}
	publish_runs(t, &r, .Completed, ..numbers[:])
	draw(t, &r)
	s := state_of(&r)
	testing.expect_value(t, s.run, u64(30))
	key :: proc(r: ^Rig, code: u16) {
		appshell.shell_key(r.sh, {kind = .Down, key_code = code, modifiers = {.Function, .Numeric_Pad}})
	}
	key(&r, window.KEY_DOWN)
	testing.expect_value(t, s.run, u64(29))
	key(&r, window.KEY_UP)
	key(&r, window.KEY_UP) // stays at the top
	testing.expect_value(t, s.run, u64(30))
	show(t, &r, 30, 0)
	draw(t, &r)
	key(&r, window.KEY_RIGHT)
	key(&r, window.KEY_DOWN)
	testing.expect_value(t, s.attempt, u64(1))
	key(&r, window.KEY_DOWN)
	testing.expect_value(t, s.attempt, u64(2))
	key(&r, window.KEY_UP)
	testing.expect_value(t, s.attempt, u64(1))
	testing.expect_value(t, s.run, u64(30))
	key(&r, window.KEY_LEFT)
	for _ in 0 ..< 19 {key(&r, window.KEY_DOWN)}
	testing.expect_value(t, s.run, u64(11))
	testing.expect_value(t, s.attempt, u64(0))
	// Row 19 ends at 880 points of a 776 point list.
	testing.expect_value(t, s.runs.offset, i64(104 * 64))
}
