#+test
#+build darwin
package timeline_screen

import runhost "../../runhost"
import "core:strings"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import runhome "../../runhome"
import runs_screen "../runs"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import txt "../../../vendor/emaki/odin/gekko/text"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

// The screen in a shell next to the Runs screen. No worker runs: snapshots are
// published by hand and actions are finished by hand.
@(private = "file")
Rig :: struct {
	hub:    ^appmodel.Hub,
	reader: ^Reader,
	sh:     ^appshell.Shell,
	// Allocations each publication made by hand may still make; nil: all.
	allowed: Maybe(int),
}

// False with nothing left to close.
@(private = "file")
rig_open :: proc(t: ^testing.T, r: ^Rig, f: ^Fake) -> bool {
	r^ = {}
	hub, made := appmodel.hub_create({}, []appmodel.Source{runs_screen.SCREEN.source, SCREEN.source}, context.allocator)
	if !testing.expect(t, made) {return false}
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{runs_screen.SCREEN, SCREEN}, hub, desk, context.allocator)
	if !testing.expect(t, ok) {
		appmodel.hub_destroy(hub)
		return false
	}
	reader := fake_opened(t, f)
	if reader == nil {
		appshell.shell_destroy(sh)
		appmodel.hub_destroy(hub)
		return false
	}
	r^ = {hub = hub, reader = reader, sh = sh}
	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
	return true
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

// The hub does not export the name of its snapshot type.
@(private = "file")
Snapshot_Handle :: type_of(appmodel.Model{}.current[0])

// A snapshot filled by hand, under the allocation limit of the rig.
@(private = "file")
Publication :: struct {
	snapshot: Snapshot_Handle,
	draft:    appmodel.Draft,
}

// False with nothing to release.
// lifetime: the caller's limit outlives the draft, which allocates
// through it.
@(private = "file")
publication_begin :: proc(r: ^Rig, limit: ^Short, out: ^Publication) -> bool {
	held := r.hub.allocator
	left, limited := r.allowed.?
	limit^ = {backing = held, left = left}
	if limited {r.hub.allocator = {procedure = short_proc, data = limit}}
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	r.hub.allocator = held
	if !ok {return false}
	if limited {
		limit.backing = draft.allocator
		draft.allocator = {procedure = short_proc, data = limit}
	}
	out^ = {snapshot, draft}
	return true
}

// The hub owns the snapshot from here.
@(private = "file")
publication_send :: proc(r: ^Rig, section: int, p: Publication) {
	appmodel.read_complete(r.hub, section, p.snapshot, p.draft, .Published, {})
	turn(r)
}

@(private = "file")
publication_drop :: proc(r: ^Rig, p: Publication) {
	appmodel.snapshot_free(p.snapshot, r.hub.allocator)
}

// Newest first, all of workflow daily v3. Made by hand: no Runs reader runs.
@(private = "file")
publish_runs :: proc(r: ^Rig, state: runhome.State, numbers: ..u64) -> bool {
	limit: Short
	p: Publication
	if !publication_begin(r, &limit, &p) {return false}
	data, made := appmodel.draft_new(&p.draft, runs_screen.Data)
	if !made {
		publication_drop(r, p)
		return false
	}
	rows, err := make([]runs_screen.Row, len(numbers), p.draft.allocator)
	if err != nil || len(rows) != len(numbers) {
		publication_drop(r, p)
		return false
	}
	for &row, i in rows {
		row.number, row.state, row.version = numbers[i], state, 3
		row.workflow_n = copy(row.workflow[:], "daily")
	}
	data^ = {rows = rows, total = len(numbers)}
	publication_send(r, 0, p)
	return true
}

// A Timeline snapshot that only counts replaced attempts.
@(private = "file")
publish_omitted :: proc(r: ^Rig, run: u64, omitted: int) -> bool {
	limit: Short
	p: Publication
	if !publication_begin(r, &limit, &p) {return false}
	data, made := appmodel.draft_new(&p.draft, Data)
	if !made {
		publication_drop(r, p)
		return false
	}
	data^ = {run = run, recorded = true, omitted = omitted}
	publication_send(r, 1, p)
	return true
}

// One read of the Timeline source, completed as the worker completes it, and one
// turn of the main thread. full: as after a refresh.
@(private = "file")
feed :: proc(t: ^testing.T, r: ^Rig, full := false) -> appmodel.Read_Status {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, ok) {return .Failed}
	problem: appmodel.Problem
	status := reader_read(r.reader, full, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 1, snapshot, draft, status, problem)
	turn(r)
	return status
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
	if !testing.expect(t, ok && action.verb == VERB_SHOW) {return}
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

@(private = "file")
arrow :: proc(r: ^Rig, code: u16) {
	appshell.shell_key(r.sh, {kind = .Down, key_code = code, modifiers = {.Function, .Numeric_Pad}})
}

// Row i of the run list covers y = 64 + 44 i to 108 + 44 i from x = 200 to 440.
@(test)
follows_selection :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	{
		r: Rig
		if !rig_open(t, &r, &f) {return}
		defer rig_close(&r)
		if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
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
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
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
	if !testing.expect(t, fake_history(&f, 1, "answer") != nil) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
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
		if !rig_open(t, &r, &f) {return}
		defer rig_close(&r)
		if !testing.expect(t, publish_runs(&r, .Completed)) {return}
		expect_text(t, &r, "No runs yet. Start one with: noko run <workflow>")
	}
	run := fake_history(&f, 1, "answer")
	if !testing.expect(t, run != nil) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Completed, 3, 1)) {return}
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
	if !testing.expect(t, fake_put(&f, string(name[:]), transmute([]u8)string("other!"))) {return}
	run.stamp += 1
	state_of(&r).attempt = 2
	fake_show(t, r.reader, 1, 2)
	_ = feed(t, &r, full = true)
	expect_text(t, &r, "The stored output does not match the run and is not shown.")
	f.file_state = .Failed
	_ = feed(t, &r, full = true)
	expect_text(t, &r, "The output cannot be read.")
	f.file_state = .Read

	// An open run whose process is gone.
	other: Fake
	defer fake_done(&other)
	if !testing.expect(t, fake_history(&other, 1, "answer", ended = false) != nil) {return}
	held: Rig
	if !rig_open(t, &held, &other) {return}
	defer rig_close(&held)
	if !testing.expect(t, publish_runs(&held, .Nonterminal, 1)) {return}
	draw(t, &held)
	show(t, &held, 1, 2)
	expect_text(t, &held, "This step has not finished.")
	testing.expect(t, drawn(&held, "Run 1 · daily v3 · Nonterminal · not running"))

	// Replaced attempts that are no longer kept.
	if !testing.expect(t, publish_omitted(&held, 1, 12)) {return}
	expect_text(t, &held, "12 replaced attempts are not shown.")
}

@(test)
keyboard :: proc(t: ^testing.T) {
	arrow_at_an_end_redraws(t)
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fake_history(&f, 30, "answer") != nil) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	numbers: [30]u64
	for &n, i in numbers {n = u64(30 - i)}
	if !testing.expect(t, publish_runs(&r, .Completed, ..numbers[:])) {return}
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

@(private = "file")
CANNOT_READ :: "Run 1 cannot be read."

@(test)
failed_view_reads :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	run := fake_history(&f, 1, "answer")
	if !testing.expect(t, run != nil) {return}
	run.reason = .IO
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Completed, 1)) {return}
	draw(t, &r)
	fake_show(t, r.reader, 1, 0)
	health := &r.sh.model.health[1]

	// The first read fails: nothing to hold, and nothing is asked yet.
	testing.expect_value(t, feed(t, &r), appmodel.Read_Status.Failed)
	draw(t, &r)
	testing.expect(t, health.failed)
	testing.expect_value(t, appmodel.problem_text(&health.problem), CANNOT_READ)
	testing.expect(t, r.sh.model.current[1] == nil)
	testing.expect(t, drawn(&r, CANNOT_READ) && drawn(&r, "Loading run 1…"))
	testing.expect_value(t, step_targets(&r), 0)
	testing.expect_value(t, r.hub.queued, 0)

	run.reason = .None
	testing.expect_value(t, feed(t, &r), appmodel.Read_Status.Published)
	draw(t, &r)
	testing.expect(t, !health.failed)
	testing.expect(t, drawn(&r, "2 steps · 3.0 s") && !drawn(&r, CANNOT_READ))
	held := r.sh.model.current[1]
	if !testing.expect(t, held != nil) {return}
	revision := held.revision
	want, _ := show_key(1, 0)
	testing.expect_value(t, finish(t, &r), want)

	// A full read of the closed run fails: the rows stay.
	run.reason = .IO
	testing.expect_value(t, feed(t, &r, full = true), appmodel.Read_Status.Failed)
	draw(t, &r)
	testing.expect(t, health.failed)
	testing.expect_value(t, appmodel.problem_text(&health.problem), CANNOT_READ)
	testing.expect(t, r.sh.model.current[1] == held && held.revision == revision)
	testing.expect(t, drawn(&r, CANNOT_READ) && drawn(&r, "2 steps · 3.0 s"))
	testing.expect_value(t, step_targets(&r), 2)

	// The same stamp again: nothing to publish, and the problem is gone.
	run.reason = .None
	testing.expect_value(t, feed(t, &r), appmodel.Read_Status.Unchanged)
	draw(t, &r)
	testing.expect(t, !health.failed)
	testing.expect(t, r.sh.model.current[1] == held && held.revision == revision)
	testing.expect(t, drawn(&r, "2 steps · 3.0 s") && !drawn(&r, CANNOT_READ))
}

// Step row 0 covers y = 100 to 128 from x = 440.
@(test)
stale_step_hits :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fake_history(&f, 1, "first") != nil) {return}
	if !testing.expect(t, fake_history(&f, 2, "second") != nil) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
	draw(t, &r)
	feed(t, &r) // the empty snapshot
	finish(t, &r)
	feed(t, &r)
	draw(t, &r)
	s := state_of(&r)
	testing.expect_value(t, s.run, u64(2))
	testing.expect_value(t, step_targets(&r), 2)

	// Events is chosen and the step rows are still in the scene: a click on one
	// selects and asks nothing.
	press(&r, 562, 82) // Events
	press(&r, 600, 114)
	testing.expect_value(t, s.tab, Tab.Events)
	testing.expect_value(t, s.attempt, u64(0))
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	press(&r, 466, 82) // Steps
	draw(t, &r)
	testing.expect_value(t, s.tab, Tab.Steps)
	press(&r, 600, 114)
	testing.expect_value(t, s.attempt, u64(1))
	chosen, _ := show_key(2, 1)
	testing.expect_value(t, finish(t, &r), chosen)
	testing.expect_value(t, r.hub.queued, 0)
	// Run 1 and back by the run list, for what follows: another run clears the
	// step, and the list has the keys again.
	press(&r, 300, 130) // run 1
	finish(t, &r)
	draw(t, &r)
	press(&r, 300, 86) // run 2
	finish(t, &r)
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, s.run, u64(2))
	testing.expect_value(t, s.attempt, u64(0))
	testing.expect_value(t, s.focus, Focus.Runs)
	testing.expect_value(t, step_targets(&r), 2)

	// Pressed on run 2, released on run 1 before anything is drawn.
	appshell.shell_pointer(r.sh, {kind = .Down, x = 600, y = 114})
	arrow(&r, window.KEY_DOWN)
	testing.expect_value(t, s.run, u64(1))
	appshell.shell_pointer(r.sh, {kind = .Up, x = 600, y = 114})
	testing.expect_value(t, s.attempt, u64(0))
	testing.expect_value(t, s.focus, Focus.Runs)
	want, _ := show_key(1, 0)
	testing.expect_value(t, finish(t, &r), want)
	testing.expect_value(t, r.hub.queued, 0)

	// The same, released after step 1 of run 1 is drawn in that place.
	arrow(&r, window.KEY_UP)
	finish(t, &r)
	feed(t, &r)
	draw(t, &r)
	appshell.shell_pointer(r.sh, {kind = .Down, x = 600, y = 114})
	arrow(&r, window.KEY_DOWN)
	finish(t, &r)
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, step_targets(&r), 2)
	appshell.shell_pointer(r.sh, {kind = .Up, x = 600, y = 114})
	testing.expect_value(t, s.attempt, u64(0))
	testing.expect_value(t, s.focus, Focus.Runs)
	testing.expect_value(t, r.hub.queued, 0)

	// A fresh click asks once.
	press(&r, 600, 114)
	testing.expect_value(t, s.attempt, u64(1))
	want, _ = show_key(1, 1)
	testing.expect_value(t, finish(t, &r), want)
	draw(t, &r)
	testing.expect_value(t, r.hub.queued, 0)
}

@(private = "file")
TOO_LARGE :: "Run 8796093022208 has a number too large to show its steps."

@(private = "file")
run_targets :: proc(r: ^Rig) -> (n: int) {
	for c in ui.window_commands(&r.sh.scene) {
		if c.kind == .Target && u64(c.id) >> 56 == u64(KIND_RUN) {n += 1}
	}
	return
}

// Nothing is loading, nothing has a target and the reader is paused.
@(private = "file")
expect_too_large :: proc(t: ^testing.T, r: ^Rig, loc := #caller_location) {
	draw(t, r)
	testing.expect_value(t, state_of(r).run, MAX_RUN + 1, loc = loc)
	testing.expect(t, drawn(r, TOO_LARGE), loc = loc)
	testing.expect(t, !drawn(r, "Loading run 8796093022208…"), loc = loc)
	testing.expect_value(t, step_targets(r), 0, loc = loc)
	testing.expect_value(t, r.hub.queued, 0, loc = loc)
}

@(test)
unsupported_run_numbers :: proc(t: ^testing.T) {
	testing.expect_value(t, MAX_RUN + 1, u64(8796093022208))
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fake_history(&f, MAX_RUN, "answer") != nil) {return}
	want, ok := show_key(MAX_RUN, 0)
	testing.expect(t, ok)
	{
		// The largest supported number is followed at first display.
		r: Rig
		if !rig_open(t, &r, &f) {return}
		defer rig_close(&r)
		if !testing.expect(t, publish_runs(&r, .Completed, MAX_RUN)) {return}
		draw(t, &r)
		feed(t, &r)
		testing.expect_value(t, finish(t, &r), want)
	}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Completed, MAX_RUN + 1, MAX_RUN)) {return}
	draw(t, &r)
	feed(t, &r) // the empty snapshot
	expect_too_large(t, &r)
	testing.expect_value(t, run_targets(&r), 1)
	press(&r, 300, 86) // its row has no target
	expect_too_large(t, &r)

	press(&r, 300, 130)
	testing.expect_value(t, finish(t, &r), want)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "2 steps · 3.0 s"))
	testing.expect_value(t, step_targets(&r), 2)

	// Back by arrow: the reader is paused, then asked for the valid run again.
	arrow(&r, window.KEY_UP)
	testing.expect_value(t, finish(t, &r), u64(0))
	feed(t, &r)
	expect_too_large(t, &r)
	arrow(&r, window.KEY_DOWN)
	testing.expect_value(t, finish(t, &r), want)

	// From the status menu.
	view := appshell.View{shell = r.sh, section = 1, area = {200, 0, 1180, 840}, theme = &r.sh.theme}
	SCREEN.event(r.sh.states[1], &view, {kind = .Open_Key, open = MAX_RUN + 1})
	r.sh.dirty = true
	testing.expect_value(t, finish(t, &r), u64(0))
	expect_too_large(t, &r)
}

// A publication made by hand: these attempts, all done, and count events.
@(private = "file")
publish_attempts :: proc(r: ^Rig, run, attempt: u64, numbers: []u64, count := 0) -> bool {
	limit: Short
	p: Publication
	if !publication_begin(r, &limit, &p) {return false}
	data, made := appmodel.draft_new(&p.draft, Data)
	if !made {
		publication_drop(r, p)
		return false
	}
	rows, rerr := make([]Step_Row, len(numbers), p.draft.allocator)
	events, eerr := make([]Event_Line, count, p.draft.allocator)
	if rerr != nil || eerr != nil || len(rows) != len(numbers) || len(events) != count {
		publication_drop(r, p)
		return false
	}
	for &row, i in rows {
		n := numbers[i]
		row.ticket = {run_id = run, serial = u32(n), step = u32(n - 1)}
		row.attempt, row.ordinal = n, 1
		row.launched, row.closed, row.phase = true, true, .Done
	}
	for &line, i in events {
		line.row = {revision = u64(i + 2), kind = .Reserve}
	}
	data^ = {run = run, attempt = attempt, recorded = true, attempts = rows, step_count = len(rows), events = events, output = .Not_Stored}
	publication_send(r, 1, p)
	return true
}

@(test)
index_follows_rows :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fake_history(&f, 1, "answer") != nil) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
	draw(t, &r)
	press(&r, 300, 130) // run 1
	feed(t, &r)
	finish(t, &r)
	feed(t, &r)
	draw(t, &r)
	press(&r, 600, 142) // step row 1, attempt 2
	finish(t, &r)
	feed(t, &r)
	s := state_of(&r)
	data, ok := appmodel.model_data(&r.sh.model, ID, Data)
	if !testing.expect(t, ok) {return}
	testing.expect_value(t, data.step_count, 2)
	expect_text(t, &r, "answer")
	testing.expect(t, drawn(&r, "Run 1 · daily v3 · Completed") && drawn(&r, "2 steps · 3.0 s") && drawn(&r, "Output of step 2"))

	// Only the Runs rows change: the run moves, leaves and comes back.
	if !testing.expect(t, publish_runs(&r, .Nonterminal, 3, 2, 1)) {return}
	expect_text(t, &r, "Run 1 · daily v3 · Nonterminal · not running")
	testing.expect(t, drawn(&r, "2 steps · 3.0 s") && drawn(&r, "answer"))
	testing.expect_value(t, s.run_place.at, 2)
	if !testing.expect(t, publish_runs(&r, .Completed, 3, 2)) {return}
	expect_text(t, &r, "Run 1")
	testing.expect_value(t, s.run_place.at, -1)
	if !testing.expect(t, publish_runs(&r, .Completed, 1, 3, 2)) {return}
	expect_text(t, &r, "Run 1 · daily v3 · Completed")
	testing.expect_value(t, s.run_place.at, 0)

	// The selected attempt is reordered, overwritten and back.
	if !testing.expect(t, publish_attempts(&r, 1, 2, {2, 1})) {return}
	expect_text(t, &r, "Output of step 2")
	testing.expect_value(t, s.attempt_place.at, 0)
	if !testing.expect(t, publish_attempts(&r, 1, 2, {1, 3})) {return}
	expect_text(t, &r, "Select a step to see its output.")
	testing.expect(t, drawn(&r, "Output") && !drawn(&r, "Output of step 2"))
	testing.expect_value(t, s.attempt_place.at, -1)
	if !testing.expect(t, publish_attempts(&r, 1, 2, {1, 3, 2})) {return}
	expect_text(t, &r, "Output of step 2")
	testing.expect_value(t, s.attempt_place.at, 2)

	// An arrow after a replacement steps from where the run is now. Run 1 is
	// the last of 30 rows; row 28 ends at 29 * 44 = 1276 of a 776 point list.
	numbers: [30]u64
	for &n, i in numbers {n = u64(30 - i)}
	if !testing.expect(t, publish_runs(&r, .Completed, ..numbers[:])) {return}
	draw(t, &r)
	arrow(&r, window.KEY_LEFT)
	arrow(&r, window.KEY_UP)
	testing.expect_value(t, s.run, u64(2))
	testing.expect_value(t, s.runs.offset, i64(500 * 64))
}

// Every allocation of a hand-made publication, and of the work measure, refused
// in turn.
@(test)
refused_setup_publishes_nothing :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	// The snapshot, the data and the rows.
	for left in 0 ..< 3 {
		r.allowed = left
		testing.expect(t, !publish_runs(&r, .Completed, 2, 1))
		testing.expect(t, r.hub.pending[0] == nil && r.sh.model.current[0] == nil)
	}
	r.allowed = nil
	if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
	held := r.sh.model.current[0]
	// The snapshot, the data, the rows and the events.
	for left in 0 ..< 4 {
		r.allowed = left
		testing.expect(t, !publish_attempts(&r, 1, 0, {1, 2}, 2))
		testing.expect(t, r.hub.pending[1] == nil && r.sh.model.current[1] == nil)
	}
	for left in 0 ..< 2 {
		r.allowed = left
		testing.expect(t, !publish_omitted(&r, 1, 12))
		testing.expect(t, r.hub.pending[1] == nil && r.sh.model.current[1] == nil)
	}
	testing.expect(t, held != nil && r.sh.model.current[0] == held)

	for left in 0 ..< 2 {
		short := Short{backing = context.temp_allocator, left = left}
		out, ok := work_of(t, 40, 40, 40, false, {procedure = short_proc, data = &short})
		testing.expect(t, !ok)
		testing.expect_value(t, out, [SAMPLES]int{})
	}
}

@(private = "file")
SAMPLES :: 10

// Rows drawn or compared after each input, with the selection first or last.
// The runs list shows 776 / 44 and the steps 500 / 28, so 18 rows each; the
// events show 740 / 24, so 31.
@(private = "file")
work_of :: proc(t: ^testing.T, runs, attempts, events: int, last: bool, scratch := context.temp_allocator) -> (out: [SAMPLES]int, ok: bool) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	numbers, nerr := make([]u64, runs, scratch)
	if nerr != nil || runs == 0 || len(numbers) != runs {return}
	for &n, i in numbers {n = u64(runs - i)}
	rows, rerr := make([]u64, attempts, scratch)
	if rerr != nil || attempts == 0 || len(rows) != attempts {return}
	for &n, i in rows {n = u64(i + 1)}
	if !publish_runs(&r, .Completed, ..numbers) {return}
	run := numbers[runs - 1 if last else 0]
	attempt := rows[attempts - 1 if last else 0]
	s := state_of(&r)
	s.run, s.attempt = run, attempt
	if !publish_attempts(&r, run, attempt, rows, events) {return}
	if last {s.runs.offset, s.steps.offset, s.events.offset = 1 << 40, 1 << 40, 1 << 40}
	draw(t, &r)
	away, back: u16 = window.KEY_DOWN, window.KEY_UP
	if last {away, back = back, away}

	sample :: proc(t: ^testing.T, r: ^Rig, out: ^[SAMPLES]int, at: ^int) {
		r.sh.dirty = true
		draw(t, r)
		s := state_of(r)
		out[at^], s.visits = s.visits, 0
		at^ += 1
	}
	at := 0
	s.visits = 0
	sample(t, &r, &out, &at) // 0: a frame of the steps
	appshell.shell_scroll(r.sh, {x = 600, y = 300, dy = -90, precise = true})
	sample(t, &r, &out, &at)
	appshell.shell_scroll(r.sh, {x = 600, y = 300, dy = 90, precise = true})
	sample(t, &r, &out, &at)
	s.focus = .Rows
	arrow(&r, away)
	sample(t, &r, &out, &at)
	arrow(&r, back)
	sample(t, &r, &out, &at)
	s.tab = .Events
	sample(t, &r, &out, &at) // 5: a frame of the events
	arrow(&r, away)
	sample(t, &r, &out, &at)
	s.tab, s.focus = .Steps, .Runs
	sample(t, &r, &out, &at)
	arrow(&r, away)
	sample(t, &r, &out, &at)
	arrow(&r, back)
	sample(t, &r, &out, &at)
	return out, testing.expect_value(t, at, SAMPLES)
}

// The work of a frame, a scroll step and an arrow follows the rows on screen,
// not the number of runs, attempts or events.
@(test)
work_follows_view :: proc(t: ^testing.T) {
	for last in ([?]bool{false, true}) {
		small, small_ok := work_of(t, 40, 40, 40, last)
		large, large_ok := work_of(t, 256, 512, 4095, last)
		if !testing.expect(t, small_ok && large_ok) {return}
		testing.expect_value(t, large, small)
		testing.expect_value(t, large[0], 36)
		testing.expect_value(t, large[5], 49)
		for n in large {
			// Visible rows, one partial row per list and no search.
			testing.expectf(t, n <= 52, "%d rows visited, last %v", n, last)
		}
	}
}

// A read of the runs that published nothing: Failed with this text, or
// Unchanged.
@(private = "file")
runs_read :: proc(r: ^Rig, status: appmodel.Read_Status, text := "") -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !ok {return false}
	problem: appmodel.Problem
	appmodel.problem_set(&problem, text)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	turn(r)
	return true
}

// The warning in the run column is cut to its width.
@(private = "file")
flagged_stale :: proc(r: ^Rig) -> bool {
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if strings.has_prefix(label.text, "Out of date.") {return true}
	}
	return false
}

@(test)
runs_failure_is_flagged :: proc(t: ^testing.T) {
	BROKEN :: "The runs folder cannot be read."
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)

	// Before any rows: a failure, neither loading nor empty.
	if !testing.expect(t, runs_read(&r, .Failed, BROKEN)) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, BROKEN) && !drawn(&r, "Loading runs…"))

	if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
	draw(t, &r)
	testing.expect(t, !drawn(&r, BROKEN) && !flagged_stale(&r))
	press(&r, 300, 130) // run 1
	s := state_of(&r)
	testing.expect_value(t, s.run, u64(1))
	revision := appmodel.model_revision(&r.sh.model, runs_screen.ID)
	draw(t, &r)

	if !testing.expect(t, runs_read(&r, .Failed, BROKEN)) {return}
	testing.expect(t, r.sh.dirty) // health alone redraws this screen
	draw(t, &r)
	testing.expect(t, flagged_stale(&r))
	testing.expect_value(t, run_targets(&r), 2) // the rows stay
	testing.expect_value(t, s.run, u64(1))

	if !testing.expect(t, runs_read(&r, .Unchanged)) {return}
	testing.expect(t, r.sh.dirty)
	draw(t, &r)
	testing.expect(t, !flagged_stale(&r))
	testing.expect_value(t, run_targets(&r), 2)
	testing.expect_value(t, s.run, u64(1))
	testing.expect_value(t, appmodel.model_revision(&r.sh.model, runs_screen.ID), revision)
}

// The notice that starts with this is drawn, and its measured box meets neither
// of the two tab targets.
@(private = "file")
notice_clears_tabs :: proc(t: ^testing.T, r: ^Rig, prefix: string, loc := #caller_location) {
	found, tabs := 0, 0
	for label in r.sh.frame.labels[:r.sh.frame.label_count] {
		if !strings.has_prefix(label.text, prefix) {continue}
		found += 1
		metrics, err := txt.font_measure(&r.sh.frame.fonts[.Body], label.text)
		testing.expect_value(t, err, txt.Error.None, loc = loc)
		left, right := f32(label.baseline.x), f32(label.baseline.x) + f32(metrics.advance)
		top, bottom := f32(label.baseline.y - label.size_pt), f32(label.baseline.y + 0.4 * label.size_pt)
		for c in ui.window_commands(&r.sh.scene) {
			kind := u8(u64(c.id) >> 56)
			if c.kind != .Target || (kind != KIND_STEPS_TAB && kind != KIND_EVENTS_TAB) {continue}
			tabs += 1
			apart := right <= c.rect.left || c.rect.left + c.rect.width <= left || bottom <= c.rect.top || c.rect.top + c.rect.height <= top
			testing.expect(t, apart, loc = loc)
		}
	}
	testing.expect_value(t, found, 1, loc = loc)
	testing.expect_value(t, tabs, 2, loc = loc)
}

// The rows go while the detail of the chosen run stays: the notice of the run
// list keeps to its column. The tabs cover x = 456 to 648, y = 64 to 100.
@(test)
runs_notice_clears_the_tabs :: proc(t: ^testing.T) {
	BROKEN :: "The runs folder cannot be read."
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Completed, 1)) {return}
	draw(t, &r)
	press(&r, 300, 86) // run 1
	s := state_of(&r)
	testing.expect_value(t, s.run, u64(1))
	if !testing.expect(t, publish_omitted(&r, 1, 12)) {return}
	draw(t, &r)

	if !testing.expect(t, publish_runs(&r, .Completed)) {return}
	draw(t, &r)
	notice_clears_tabs(t, &r, "No runs yet")

	if !testing.expect(t, runs_read(&r, .Failed, BROKEN)) {return}
	draw(t, &r)
	notice_clears_tabs(t, &r, "The runs")
	testing.expect(t, !r.sh.model.health[1].failed)
	press(&r, 562, 82) // Events
	testing.expect_value(t, s.tab, Tab.Events)
	draw(t, &r)
	press(&r, 466, 82) // Steps
	testing.expect_value(t, s.tab, Tab.Steps)
	draw(t, &r)
	testing.expect_value(t, s.run, u64(1))
	testing.expect(t, drawn(&r, "12 replaced attempts are not shown."))

	if !testing.expect(t, runs_read(&r, .Unchanged)) {return}
	draw(t, &r)
	notice_clears_tabs(t, &r, "No runs yet")

	if !testing.expect(t, publish_runs(&r, .Completed, 1)) {return}
	draw(t, &r)
	testing.expect_value(t, run_targets(&r), 1)
	testing.expect_value(t, s.run, u64(1))
	testing.expect(t, drawn(&r, "12 replaced attempts are not shown."))
}

// A snapshot published while another screen is shown is drawn on switching, and
// Runs data redraws this screen while it is shown.
@(test)
inactive_data_waits_for_switch :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	if !testing.expect(t, publish_runs(&r, .Nonterminal, 1)) {return}
	draw(t, &r)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_1, modifiers = {.Command}})
	draw(t, &r)
	if !testing.expect(t, publish_omitted(&r, 1, 12)) {return}
	testing.expect(t, !r.sh.dirty)
	testing.expect(t, r.sh.model.current[1] != nil)
	appshell.shell_key(r.sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
	testing.expect(t, r.sh.dirty)
	draw(t, &r)
	testing.expect(t, drawn(&r, "12 replaced attempts are not shown."))
	if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
	testing.expect(t, r.sh.dirty)
}

// The Runs section holds the only slot. Its result wakes the screen once, and
// after the frame is shown the latest selection is asked for.
@(test)
refused_follow_wakes_once :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	r.hub.room = 1
	_, posted := appmodel.hub_post(r.hub, 0, 0, 0)
	if !testing.expect(t, posted) {return}
	if !testing.expect(t, publish_runs(&r, .Completed, 2, 1)) {return}
	draw(t, &r)
	feed(t, &r) // the source is open: the follow is due and refused
	draw(t, &r)
	press(&r, 300, 130) // run 1
	draw(t, &r)
	press(&r, 300, 86) // run 2
	draw(t, &r)
	press(&r, 300, 130) // run 1
	draw(t, &r)
	testing.expect_value(t, r.hub.queued, 1)
	turn(&r)
	testing.expect(t, !r.sh.dirty)

	other, took := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, took && other.section == 0) {return}
	appmodel.hub_finish_action(r.hub, other, 0)
	turn(&r)
	testing.expect(t, r.sh.dirty)
	testing.expect_value(t, r.hub.queued, 0) // not before the frame is shown
	draw(t, &r)
	testing.expect_value(t, r.hub.queued, 1)
	want, _ := show_key(1, 0)
	testing.expect_value(t, finish(t, &r), want)
	draw(t, &r)
	testing.expect_value(t, r.hub.queued, 0)
}

// An arrow at an end of the runs or steps list brings its row back into view
// without moving the selection, so it has to redraw. 30 runs of 44 in a list
// 776 high end at 1320 - 776 = 544; 100 steps of 28 in a list 500 high end at
// 2800 - 500 = 2300.
@(private = "file")
arrow_at_an_end_redraws :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fake_history(&f, 30, "answer") != nil) {return}
	r: Rig
	if !rig_open(t, &r, &f) {return}
	defer rig_close(&r)
	numbers: [30]u64
	for &n, i in numbers {n = u64(30 - i)}
	if !testing.expect(t, publish_runs(&r, .Completed, ..numbers[:])) {return}
	draw(t, &r)
	draw(t, &r)
	s := state_of(&r)
	key :: proc(r: ^Rig, code: u16) {
		appshell.shell_key(r.sh, {kind = .Down, key_code = code, modifiers = {.Function, .Numeric_Pad}})
	}
	for steps in ([2]bool{false, true}) {
		count := 30
		if steps {
			// The steps are those of the selected run, the last one by now.
			attempts: [100]u64
			for &n, i in attempts {n = u64(i + 1)}
			if !testing.expect(t, publish_attempts(&r, s.run, 0, attempts[:])) {return}
			key(&r, window.KEY_RIGHT)
			draw(t, &r)
			count = len(attempts)
		}
		list := &s.steps if steps else &s.runs
		x: f64 = 600 if steps else 300
		end := i64(2300 * 64) if steps else i64(544 * 64)
		for last in ([2]bool{false, true}) {
			code: u16 = window.KEY_DOWN if last else window.KEY_UP
			near := end if last else 0
			far := i64(0) if last else end
			for _ in 0 ..< count {key(&r, code)}
			appshell.shell_scroll(r.sh, {x = x, y = 300, dy = 100000 if last else -100000, precise = true})
			draw(t, &r)
			testing.expect(t, !r.sh.dirty)
			testing.expect_value(t, list.offset, far)
			run, attempt := s.run, s.attempt
			key(&r, code)
			testing.expect(t, r.sh.dirty)
			testing.expect_value(t, s.run, run)
			testing.expect_value(t, s.attempt, attempt)
			testing.expect_value(t, list.offset, near)
			draw(t, &r)
			key(&r, code)
			testing.expect(t, !r.sh.dirty)
		}
	}
}
