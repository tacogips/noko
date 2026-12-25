#+test
#+build darwin
// Tests 14 to 21 of docs/migration/noko-app-topics.md, section 10. The window
// is never made: the shell draws offscreen and the pointer and keys are fed in.
//
// Places at 1380 x 840 with no problem line. Topic row i covers x 200 to 500,
// y 64 + 44 i to 108 + 44 i. Line i covers x 500 to 1380, y 120 + 32 i to
// 152 + 32 i. Pause topic covers x 1224 to 1364, y 76 to 108. "Cancel task" and
// "Keep running" cover x 1224 to 1364, "Yes, cancel" 1076 to 1216, all at
// y 796 to 828.
package topics_screen

import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:testing"

import appmodel "../../appmodel"
import appshell "../../appshell"
import barcheck "../../appshell/barcheck"
import decide "../../appshell/decide"
import tp "../../topics"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private = "file")
RIGHT_X :: 1294.0
@(private = "file")
LEFT_X :: 1146.0
@(private = "file")
BAR_Y :: 812.0
@(private = "file")
EDIT_Y :: 92.0
@(private = "file")
LINE_X :: 700.0

@(private = "file")
Rig :: struct {
	hub:    ^appmodel.Hub,
	reader: ^Reader,
	sh:     ^appshell.Shell,
}

// False without memory, with nothing left to close. The fake must outlive the rig.
@(private = "file")
rig_open :: proc(r: ^Rig, f: ^Fake, a := context.allocator) -> bool {
	r^ = {}
	// No worker runs, so the source is never opened; feed does its work.
	hub, made := appmodel.hub_create({}, []appmodel.Source{SCREEN.source}, a)
	if !made {return false}
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create([]appshell.Screen{SCREEN}, hub, desk, a)
	if !ok {
		appmodel.hub_destroy(hub)
		return false
	}
	reader, opened := reader_open(store_of(f), "/home", a)
	if !opened {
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

@(private = "file")
turn :: proc(r: ^Rig) {
	_ = appshell.shell_turn({phase = .Live}, r.sh)
}

// What the worker and one turn of the main thread do. broken: the snapshot
// cannot be filled.
@(private = "file")
feed :: proc(t: ^testing.T, r: ^Rig, full := false, broken := false) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, ok) {return}
	failing := Failing{backing = context.allocator}
	if broken {draft.allocator = {procedure = failing_proc, data = &failing}}
	problem: appmodel.Problem
	status := reader_read(r.reader, full, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	turn(r)
}

// Appends a fixture whole, or says that it could not.
@(private = "file")
added :: proc(list: ^[dynamic]$T, items: ..T) -> bool {
	before := len(list^)
	n, err := append(list, ..items)
	return err == nil && n == len(items) && len(list^) == before + len(items)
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
key :: proc(r: ^Rig, code: u16, modifiers: window.Modifiers = {}) {
	appshell.shell_key(r.sh, {kind = .Down, key_code = code, modifiers = modifiers})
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

// An event the shell would send, for the ones a test cannot make otherwise.
@(private = "file")
send :: proc(r: ^Rig, e: appshell.Event) {
	view := appshell.View{shell = r.sh, section = 0, area = {200, 0, 1180, 840}, theme = &r.sh.theme}
	SCREEN.event(r.sh.states[0], &view, e)
}

@(private = "file")
line_y :: proc(line: int) -> f64 {
	return 120 + 32 * f64(line) + 16
}

// The oldest queued action, finished with code.
@(private = "file")
answer :: proc(t: ^testing.T, r: ^Rig, code: Act_Code) -> appmodel.Action {
	action, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok)
	appmodel.hub_finish_action(r.hub, action, u8(code))
	turn(r)
	return action
}

@(test)
select_and_draw :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:a"}, Topic_In{id = "topic:b"})) {return}
	if !testing.expect(
		t,
		added(
			&f.board,
			Task_In{id = 1, topic = "topic:a", title = "in a", kind = .Task, status = .Todo},
			Task_In{id = 2, topic = "topic:b", title = "in b", kind = .Task, status = .Todo},
		),
	) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).topic, key_of("topic:a"))
	testing.expect(t, drawn(&r, "in a") && !drawn(&r, "in b"))
	press(&r, 300, 64 + 44 + 22)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).topic, key_of("topic:b"))
	testing.expect(t, drawn(&r, "in b") && !drawn(&r, "in a"))
	inject_at(&f.topics, 0, Topic_In{id = "topic:new"})
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).topic, key_of("topic:b"))
	testing.expect_value(t, state_of(&r).topic_index, 2)
	testing.expect(t, drawn(&r, "in b"))
	pop(&f.topics) // topic:b
	pop(&f.board)
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).topic, key_of("topic:new"))
	testing.expect_value(t, state_of(&r).topic_index, 0)
}

@(private = "file")
ASK_ONE :: "Cancel the codex task of side (agent agent-1)?"
@(private = "file")
ASK_TWO :: "Cancel the codex task of side (agent agent-2)?"

@(test)
cancel_flow :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	// Listed, so that the detail header has its Pause button. Two agents of one
	// kind on one topic: the question must tell them apart.
	if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:side", life = .Active}, Topic_In{id = "topic:zeta", life = .Active})) {return}
	if !testing.expect(
		t,
		added(
			&f.agents,
			Agent_In{id = "agent-1", topic = "topic:side", agent = .Codex, state = .Running},
			Agent_In{id = "agent-2", topic = "topic:side", agent = .Codex, state = .Running},
		),
	) {return}
	if !testing.expect(t, added(&f.board, Task_In{id = 3, topic = "topic:side", title = "Write", kind = .Task, status = .Todo})) {return}
	// A fixture that cannot grow reports it, so no refusal below is its doing.
	none := Failing{backing = context.allocator}
	short := make([dynamic]Agent_In, mem.Allocator{procedure = failing_proc, data = &none})
	testing.expect(t, !added(&short, Agent_In{id = "x"}) && none.failed && len(short) == 0)

	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Pause topic"))
	press(&r, LINE_X, line_y(1)) // line 0 is the header
	draw(t, &r)
	testing.expect(t, drawn(&r, "Cancel task"))
	// The question must be on screen whole; Keep works either way.
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, ASK_ONE) && !drawn(&r, ASK_TWO))
	testing.expect_value(t, barcheck.hidden(r.sh, r.hub, &state_of(&r).confirm.phase, "Yes, cancel"), "")
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	// A low window must not print the screen's other text across the question,
	// nor leave the Pause button in the bar.
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, ASK_ONE, "Yes, cancel", "Keep running", {KIND_YES, KIND_KEEP}), "")
	testing.expect(t, barcheck.keep_narrow(r.sh))
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	// The other agent is asked about by its own ID, and only it is sent.
	press(&r, LINE_X, line_y(2))
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, ASK_TWO) && !drawn(&r, ASK_ONE))
	testing.expect_value(t, barcheck.hidden(r.sh, r.hub, &state_of(&r).confirm.phase, "Yes, cancel"), "")
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	second := answer(t, &r, .Done)
	testing.expect_value(t, second.key, key_of("agent-2"))
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	testing.expect(t, drawn(&r, "The task has ended."))

	// A result that comes after another row or topic was picked says nothing
	// there, and the next cancel works.
	for code in ([]Act_Code{.Done, .Busy}) {
		for elsewhere in ([][2]f64{{LINE_X, line_y(2)}, {300, 64 + 44 + 22}}) {
			press(&r, 300, 64 + 22)
			draw(t, &r)
			press(&r, LINE_X, line_y(1))
			draw(t, &r)
			press(&r, RIGHT_X, BAR_Y)
			draw(t, &r)
			testing.expect(t, drawn(&r, ASK_ONE))
			press(&r, LEFT_X, BAR_Y)
			testing.expect_value(t, r.hub.queued, 1)
			draw(t, &r)
			testing.expect(t, drawn(&r, "Cancelling…"))
			press(&r, elsewhere.x, elsewhere.y)
			draw(t, &r)
			testing.expect(t, !drawn(&r, "Cancelling…"))
			action := answer(t, &r, code)
			testing.expect_value(t, action.key, key_of("agent-1"))
			draw(t, &r)
			testing.expect_value(t, state_of(&r).note_n, 0)
			testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
		}
	}
	press(&r, 300, 64 + 22)
	draw(t, &r)
	press(&r, LINE_X, line_y(1))
	draw(t, &r)
	Case :: struct {
		code: Act_Code,
		text: string,
	}
	FAILED :: "The task could not be cancelled. See: noko drone status agent-1"
	cases := [?]Case {
		{.Done, "The task has ended."},
		{.Requested, "Cancel requested. The agent is being stopped."},
		{.Gone, "This task is no longer there."},
		{.Busy, "The agent tasks are in use. Try again."},
		{.Refused, FAILED},
		{.Not_Due, FAILED},
		{.Failed, FAILED},
	}
	for c in cases {
		press(&r, RIGHT_X, BAR_Y)
		draw(t, &r)
		testing.expect(t, drawn(&r, ASK_ONE))
		testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
		press(&r, LEFT_X, BAR_Y)
		testing.expect_value(t, r.hub.queued, 1)
		action := answer(t, &r, c.code)
		testing.expect_value(t, action.verb, VERB_CANCEL)
		testing.expect_value(t, action.key, key_of("agent-1"))
		draw(t, &r)
		testing.expectf(t, drawn(&r, c.text), "no text for %v", c.code)
		testing.expect_value(t, r.hub.queued, 0)
	}
	// The prompt closes when the agent ends.
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	f.agents[0].state = .Completed
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect(t, !drawn(&r, ASK_ONE))
	testing.expect(t, !drawn(&r, "Cancel task"))
	f.agents[0].state = .Running
	feed(t, &r, full = true)
	draw(t, &r)
	// Another row is picked: lines are header, agent, header, task.
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	press(&r, LINE_X, line_y(4)) // header, two agents, header, task
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	// Escape.
	draw(t, &r)
	press(&r, LINE_X, line_y(1))
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	key(&r, window.KEY_ESCAPE)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	// Return before the prompt was drawn.
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	key(&r, window.KEY_RETURN)
	testing.expect_value(t, r.hub.queued, 0)
}

@(test)
pause_flow :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:side", life = .Active})) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	// Capture each verb, refresh to its opposite, then release with and
	// without a redraw. Neither old target may post the new action.
	for redraw in ([]bool{false, true}) {
		for initial in ([]tp.Lifecycle{.Active, .Paused}) {
			f.topics[0].life = initial
			feed(t, &r, full = true)
			draw(t, &r)
			before := ui.window_pick(&r.sh.scene, {f32(RIGHT_X), f32(EDIT_Y)}).id
			appshell.shell_pointer(r.sh, {kind = .Down, x = RIGHT_X, y = EDIT_Y})
			f.topics[0].life = .Paused if initial == .Active else .Active
			feed(t, &r, full = true)
			view := appshell.View{shell = r.sh, section = 0}
			data, valid := data_of(&view)
			testing.expect(t, valid)
			if valid {testing.expect_value(t, data.topics[state_of(&r).topic_index].life, f.topics[0].life)}
			if redraw {
				draw(t, &r)
				after := ui.window_pick(&r.sh.scene, {f32(RIGHT_X), f32(EDIT_Y)}).id
				testing.expect(t, before != after)
			}
			appshell.shell_pointer(r.sh, {kind = .Up, x = RIGHT_X, y = EDIT_Y})
			testing.expect_value(t, r.hub.queued, 0)
			testing.expect_value(t, state_of(&r).edit_ticket, u64(0))
			draw(t, &r)
			press(&r, RIGHT_X, EDIT_Y)
			action := answer(t, &r, .Done)
			wanted := VERB_RESUME if initial == .Active else VERB_PAUSE
			testing.expect_value(t, action.verb, wanted)
			testing.expect_value(t, action.key, key_of("topic:side"))
		}
	}
	f.topics[0].life = .Snoozed
	feed(t, &r, full = true)
	draw(t, &r)
	press(&r, RIGHT_X, EDIT_Y)
	snoozed := answer(t, &r, .Not_Due)
	testing.expect_value(t, snoozed.verb, VERB_RESUME)
	f.topics[0].life = .Active
	feed(t, &r, full = true)
	draw(t, &r)
	appshell.shell_pointer(r.sh, {kind = .Down, x = RIGHT_X, y = EDIT_Y})
	f.topics[0].life = .Settled
	feed(t, &r, full = true)
	appshell.shell_pointer(r.sh, {kind = .Up, x = RIGHT_X, y = EDIT_Y})
	testing.expect_value(t, r.hub.queued, 0)
	f.topics[0].life = .Active
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Pause topic"))
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 1)
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := appmodel.hub_begin_action(r.hub)
	testing.expect(t, ok)
	testing.expect_value(t, action.verb, VERB_PAUSE)
	testing.expect_value(t, action.key, key_of("topic:side"))
	// An outcome with another ticket does not allow the next edit.
	send(&r, {kind = .Outcome, outcome = {ticket = action.ticket + 7, code = u8(Act_Code.Done)}})
	draw(t, &r)
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 0)
	appmodel.hub_finish_action(r.hub, action, u8(Act_Code.Done))
	turn(&r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "The topic is paused."))
	f.topics[0].life = .Paused
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Resume topic") && !drawn(&r, "Pause topic"))
	press(&r, RIGHT_X, EDIT_Y)
	resumed := answer(t, &r, .Done)
	testing.expect_value(t, resumed.verb, VERB_RESUME)
	draw(t, &r)
	testing.expect(t, drawn(&r, "The topic is active."))

	for life in ([]tp.Lifecycle{.Settled, .Archived}) {
		f.topics[0].life = life
		feed(t, &r, full = true)
		draw(t, &r)
		testing.expect(t, !drawn(&r, "Pause topic") && !drawn(&r, "Resume topic"))
		press(&r, RIGHT_X, EDIT_Y)
		testing.expect_value(t, r.hub.queued, 0)
	}
	// Seen only on the board, so not in the topic store.
	pop(&f.topics)
	if !testing.expect(t, added(&f.board, Task_In{id = 1, topic = "topic:side", title = "t", kind = .Task, status = .Todo})) {return}
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Pause topic") && !drawn(&r, "Resume topic"))
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 0)
	late_edit(t)
}

// An edit result belongs to its topic. Topic row 1 covers y = 108 to 152.
@(private = "file")
late_edit :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:side", life = .Active}, Topic_In{id = "topic:zeta", life = .Active})) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	for code in ([]Act_Code{.Done, .Busy}) {
		press(&r, 300, 64 + 22)
		draw(t, &r)
		press(&r, RIGHT_X, EDIT_Y)
		testing.expect_value(t, r.hub.queued, 1)
		press(&r, 300, 64 + 44 + 22)
		draw(t, &r)
		action := answer(t, &r, code)
		testing.expect_value(t, action.key, key_of("topic:side"))
		draw(t, &r)
		testing.expect_value(t, state_of(&r).note_n, 0)
		testing.expect_value(t, state_of(&r).edit_ticket, u64(0))
	}
	// A fresh edit on the other topic works and is reported there.
	press(&r, RIGHT_X, EDIT_Y)
	action := answer(t, &r, .Done)
	testing.expect_value(t, action.key, key_of("topic:zeta"))
	draw(t, &r)
	testing.expect(t, drawn(&r, "The topic is paused."))
	// The topic goes away and another is selected: its note goes with it.
	pop(&f.topics)
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).topic, key_of("topic:side"))
	testing.expect(t, !drawn(&r, "The topic is paused."))
}

@(test)
health_keeps_rows :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.board, Task_In{id = 1, topic = "topic:a", title = "first", kind = .Task, status = .Todo})) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	testing.expect(t, drawn(&r, "first") && !drawn(&r, "Not enough memory."))
	f.board[0].title = "second"
	feed(t, &r, full = true, broken = true)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Not enough memory.") && drawn(&r, "first"))
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Not enough memory.") && drawn(&r, "second"))
	f.board[0].title = "third"
	feed(t, &r, full = true, broken = true)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Not enough memory.") && drawn(&r, "second"))
	// A read with nothing new ends the problem and brings no rows.
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, ok) {return}
	appmodel.read_complete(r.hub, 0, snapshot, draft, .Unchanged, {})
	turn(&r)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Not enough memory.") && drawn(&r, "second"))
}

@(test)
double_click_is_safe :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", agent = .Codex, state = .Running})) {return}
	// A setup that runs out of memory, for the hub, the shell or the reader, says
	// so and leaves nothing behind.
	for limit in 0 ..< 256 {
		short := Failing{backing = context.allocator, left = limit}
		partial: Rig
		made := rig_open(&partial, &f, mem.Allocator{procedure = failing_proc, data = &short})
		if made {
			rig_close(&partial)
		} else {
			testing.expect(t, short.failed && partial.hub == nil && partial.sh == nil && partial.reader == nil)
		}
		if !short.failed {break}
		testing.expect(t, limit < 255, "setup never had enough memory")
	}
	testing.expect_value(t, f.cancels, 0)
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	press(&r, LINE_X, line_y(1))
	draw(t, &r)
	if !testing.expect_value(t, state_of(&r).picked, Picked{.Agent, key_of("agent-1")}) {return}
	if !testing.expect(t, drawn(&r, "Cancel task")) {return}
	// Two clicks before anything is drawn.
	press(&r, RIGHT_X, BAR_Y)
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	if !testing.expect(t, drawn(&r, ASK_ONE)) {return}
	// The same place now keeps the task.
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	draw(t, &r)
	testing.expect(t, !drawn(&r, ASK_ONE))
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, f.cancels, 0)
}

// Targets of one kind in the committed scene.
@(private = "file")
targets :: proc(r: ^Rig, kind: u8) -> int {
	n := 0
	for c in ui.window_commands(&r.sh.scene) {
		if c.kind == .Target && u8(u64(c.id) >> 56) == kind {n += 1}
	}
	return n
}

// False unless every topic and task asked for is there.
@(private = "file")
fill_large :: proc(f: ^Fake, topics, tasks: int, a: mem.Allocator) -> bool {
	clear(&f.topics)
	clear(&f.board)
	for i in 0 ..< topics {
		id := fmt.aprintf("topic:t%d", i, allocator = a)
		if id == "" || !added(&f.topics, Topic_In{id = id}) {return false}
	}
	for i in 0 ..< tasks {
		if !added(&f.board, Task_In{id = u64(i + 1), topic = "topic:t0", title = "task", kind = .Task, status = .Todo}) {return false}
	}
	return len(f.topics) == topics && len(f.board) == tasks
}

@(test)
visible_only :: proc(t: ^testing.T) {
	strings_arena: virtual.Arena
	if virtual.arena_init_growing(&strings_arena) != nil {testing.fail_now(t, "no arena")}
	defer virtual.arena_destroy(&strings_arena)
	a := virtual.arena_allocator(&strings_arena)
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fill_large(&f, 256, 4096, a)) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, targets(&r, KIND_TOPIC), 17)
	testing.expect_value(t, targets(&r, KIND_TASK), 20) // 21 lines, one is the header
	// Output counts: what a build emits, whatever the history holds.
	commands, labels := len(ui.window_commands(&r.sh.scene)), r.sh.frame.label_count
	// A list that cannot grow is reported, so it would not be fed or drawn.
	none := Failing{backing = context.allocator}
	cut: Fake
	cut.topics = make([dynamic]Topic_In, mem.Allocator{procedure = failing_proc, data = &none})
	cut.board = make([dynamic]Task_In, mem.Allocator{procedure = failing_proc, data = &none})
	testing.expect(t, !fill_large(&cut, 100, 100, a) && none.failed && len(cut.topics) == 0)
	// A board that stops growing after a drawable prefix is refused as well.
	// lifetime: limited outlives partial, which the defer below releases.
	limited := Failing{backing = context.allocator, left = 1}
	partial: Fake
	defer fake_done(&partial)
	room, room_err := make([dynamic]Task_In, 0, 20, mem.Allocator{procedure = failing_proc, data = &limited})
	if !testing.expect_value(t, room_err, mem.Allocator_Error.None) {return}
	partial.board = room
	if !testing.expect(t, !limited.failed && limited.left == 0) {return}
	testing.expect(t, !fill_large(&partial, 1, 100, a))
	testing.expect(t, limited.failed)
	if testing.expect_value(t, len(partial.topics), 1) {
		testing.expect_value(t, partial.topics[0].id, "topic:t0")
	}
	if testing.expect_value(t, len(partial.board), 20) {
		for task, i in partial.board {
			testing.expect_value(t, task.id, u64(i + 1))
			testing.expect_value(t, task.topic, "topic:t0")
		}
	}
	if !testing.expect(t, fill_large(&f, 100, 100, a)) {return}
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect_value(t, targets(&r, KIND_TOPIC), 17)
	testing.expect_value(t, targets(&r, KIND_TASK), 20)
	testing.expect_value(t, len(ui.window_commands(&r.sh.scene)), commands)
	testing.expect_value(t, r.sh.frame.label_count, labels)

	// The arrow keys stand on the line they go to: a walk over 1000 tasks and
	// back looks at one line a key, and at the header once each way. The first
	// publication is not steady work and is not counted.
	if !testing.expect(t, fill_large(&f, 1, 1000, a)) {return}
	feed(t, &r, full = true)
	draw(t, &r)
	s := state_of(&r)
	key(&r, window.KEY_TAB)
	s.visits = 0
	for _ in 0 ..< 1000 {key(&r, window.KEY_DOWN)}
	testing.expect_value(t, s.picked_line, 1000) // line 0 is the header
	for _ in 0 ..< 999 {key(&r, window.KEY_UP)}
	testing.expect_value(t, s.picked_line, 1)
	testing.expect(t, s.visits <= 2 * 1000 + 4)
}

@(test)
keys :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:a"}, Topic_In{id = "topic:b"})) {return}
	if !testing.expect(
		t,
		added(
			&f.board,
			Task_In{id = 1, topic = "topic:a", title = "x", kind = .Task, status = .Todo},
			Task_In{id = 2, topic = "topic:a", title = "y", kind = .Task, status = .Done},
		),
	) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	s := state_of(&r)
	key(&r, window.KEY_TAB)
	// Lines are header, x, header, y.
	Step :: struct {
		code: u16,
		line: int,
		id:   u64,
	}
	steps := [?]Step {
		{window.KEY_DOWN, 1, 1},
		{window.KEY_DOWN, 3, 2},
		{window.KEY_DOWN, 3, 2},
		{window.KEY_UP, 1, 1},
		{window.KEY_UP, 1, 1},
	}
	for step_case in steps {
		key(&r, step_case.code)
		testing.expect_value(t, s.picked_line, step_case.line)
		testing.expect_value(t, s.picked.key, step_case.id)
		// The line stood on is the one a search would find.
		view := appshell.View{shell = r.sh, section = 0}
		data, ok := data_of(&view)
		if !testing.expect(t, ok) {return}
		testing.expect_value(t, line_key(data, data.topics[s.topic_index].lines[s.picked_line]), s.picked.key)
	}
	key(&r, window.KEY_DOWN, {.Function, .Numeric_Pad})
	testing.expect_value(t, s.picked_line, 3)
	key(&r, window.KEY_UP, {.Shift})
	testing.expect_value(t, s.picked_line, 3)
	key(&r, window.KEY_TAB)
	key(&r, window.KEY_DOWN)
	testing.expect_value(t, s.topic, key_of("topic:b"))
	testing.expect_value(t, s.picked.key, u64(0))
	key(&r, window.KEY_DOWN)
	testing.expect_value(t, s.topic, key_of("topic:b"))
	key(&r, window.KEY_UP)
	testing.expect_value(t, s.topic, key_of("topic:a"))
	key(&r, window.KEY_UP)
	testing.expect_value(t, s.topic, key_of("topic:a"))
}

@(test)
menu_rows :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:other"}, Topic_In{id = "topic:side"})) {return}
	ids := [7]string{"a1", "a2", "a3", "a4", "a5", "a6", "a7"}
	for id in ids {
		if !testing.expect(t, added(&f.agents, Agent_In{id = id, topic = "topic:side", agent = .Codex, state = .Running})) {return}
	}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	feed(t, &r)
	testing.expect_value(t, r.sh.candidate.badge, 7)
	testing.expect_value(t, r.sh.candidate.count, 5)
	first := &r.sh.candidate.rows[0]
	testing.expect_value(t, string(first.title[:first.n]), "codex  side  Running")
	testing.expect_value(t, first.key, key_of("a1"))
	s := state_of(&r)
	testing.expect_value(t, s.topic, key_of("topic:other"))
	send(&r, {kind = .Open_Key, open = key_of("zzz")})
	testing.expect_value(t, s.topic, key_of("topic:other"))
	testing.expect_value(t, s.picked.key, u64(0))
	send(&r, {kind = .Open_Key, open = key_of("a6")})
	testing.expect_value(t, s.topic, key_of("topic:side"))
	testing.expect_value(t, s.picked, Picked{.Agent, key_of("a6")})
	testing.expect_value(t, s.focus, Focus.Lines)
	testing.expect_value(t, s.picked_line, 6) // after the header and five agents
}

@(private = "file")
Failing :: struct {
	backing: mem.Allocator,
	left:    int, // allocations that still succeed
	failed:  bool,
}

@(private = "file")
failing_proc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	old_memory: rawptr,
	old_size: int,
	location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	f := (^Failing)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if f.left == 0 {
			f.failed = true
			return nil, .Out_Of_Memory
		}
		f.left -= 1
	}
	return f.backing.procedure(f.backing.data, mode, size, alignment, old_memory, old_size, location)
}

// One topic, a task and a working agent: two headers and two lines.
@(private = "file")
complete :: proc(t: ^testing.T, data: ^Data, tasks: int) {
	testing.expect_value(t, len(data.topics), 1)
	testing.expect_value(t, len(data.tasks), tasks)
	testing.expect_value(t, len(data.agents), 1)
	testing.expect_value(t, len(data.working), 1)
	if len(data.topics) != 1 {return}
	testing.expect_value(t, data.topics[0].id, "topic:side")
	testing.expect_value(t, len(data.topics[0].lines), 2 + 2 * tasks)
}

@(test)
allocation_failures :: proc(t: ^testing.T) {
	// The test allocator reports leaks and double frees.
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", reason = "r", working_dir = "/w", state = .Running})) {return}
	if !testing.expect(t, added(&f.board, Task_In{id = 3, public = "p", topic = "topic:side", title = "Write", kind = .Task, status = .Todo})) {return}
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {testing.fail_now(t, "no arena")}
	defer virtual.arena_destroy(&arena)

	// Open and read, with the board failing so that a problem text is copied.
	f.results[.Board], f.why = .Failed, "the data is damaged."
	read_done := false
	for limit in 0 ..< 64 {
		virtual.arena_free_all(&arena)
		opening := Failing{backing = context.allocator, left = limit}
		r, ok := reader_open(store_of(&f), "/home", {procedure = failing_proc, data = &opening})
		if !ok {
			testing.expect(t, opening.failed)
			continue
		}
		drafting := Failing{backing = virtual.arena_allocator(&arena), left = limit}
		draft := appmodel.Draft{allocator = {procedure = failing_proc, data = &drafting}}
		problem: appmodel.Problem
		status := reader_read(r, false, nil, &draft, &problem)
		reader_close(r)
		if drafting.failed {
			testing.expect_value(t, status, appmodel.Read_Status.Failed)
			testing.expect_value(t, appmodel.problem_text(&problem), "Not enough memory.")
			continue
		}
		testing.expect_value(t, status, appmodel.Read_Status.Published)
		data := (^Data)(draft.data)
		complete(t, data, 0)
		testing.expect_value(t, data.problems[.Board], "Task board: the data is damaged.")
		read_done = true
		break
	}
	testing.expect(t, read_done, "the allocations never all succeeded")

	// assemble on its own.
	agents := []Agent_In{f.agents[0]}
	tasks := []Task_In{f.board[0]}
	stored := []Topic_In{{id = "topic:side", title = "Side"}}
	for limit in 0 ..< 64 {
		virtual.arena_free_all(&arena)
		failing := Failing{backing = virtual.arena_allocator(&arena), left = limit}
		a := mem.Allocator{procedure = failing_proc, data = &failing}
		data: Data
		if assemble(&data, stored, tasks, agents, false, a, a) {
			complete(t, &data, 1)
			return
		}
		testing.expect(t, failing.failed)
	}
	testing.expect(t, false, "the allocations never all succeeded")
}
