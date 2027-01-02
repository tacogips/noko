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
import appservice "../../appservice"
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

// A second section that only adds two items to the badge.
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

// False without memory, with nothing left to close. The fake must outlive the rig.
@(private = "file")
rig_open :: proc(r: ^Rig, f: ^Fake, a := context.allocator, second := false) -> bool {
	r^ = {}
	screens := [2]appshell.Screen{SCREEN, OTHER}
	sources := [2]appmodel.Source{SCREEN.source, OTHER.source}
	count := 2 if second else 1
	// No worker runs, so no source is opened; feed does its work.
	hub, made := appmodel.hub_create({}, sources[:count], a)
	if !made {return false}
	desk := appshell.Desk {
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, ok := appshell.shell_create(screens[:count], hub, desk, a)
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
// cannot be filled. begun false: no snapshot, so nothing was read or completed.
@(private = "file")
feed :: proc(r: ^Rig, full := false, broken := false) -> (status: appmodel.Read_Status, begun: bool) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !ok {return .Unchanged, false}
	failing := Failing{backing = context.allocator}
	if broken {draft.allocator = {procedure = failing_proc, data = &failing}}
	problem: appmodel.Problem
	status = reader_read(r.reader, full, nil, &draft, &problem)
	appmodel.read_complete(r.hub, 0, snapshot, draft, status, problem)
	turn(r)
	return status, true
}

// True when the main thread holds a publication newer than before. The data is
// borrowed until the next turn, so it is asked for again each time.
@(private = "file")
published :: proc(r: ^Rig, before: u64, status: appmodel.Read_Status, begun: bool) -> bool {
	if !begun || status != .Published {return false}
	after := appmodel.model_revision(&r.sh.model, ID)
	if after == 0 || after == before {return false}
	data, ok := appmodel.model_data(&r.sh.model, ID, Data)
	return ok && data != nil
}

// A read that must reach the screen, before anything that depends on it.
@(private = "file")
fed :: proc(t: ^testing.T, r: ^Rig, full := false, loc := #caller_location) -> bool {
	before := appmodel.model_revision(&r.sh.model, ID)
	status, begun := feed(r, full)
	return testing.expect(t, published(r, before, status, begun), "the read was not published", loc = loc)
}

// A read whose snapshot cannot be filled: it fails and publishes nothing.
@(private = "file")
refused :: proc(t: ^testing.T, r: ^Rig, loc := #caller_location) -> bool {
	before := appmodel.model_revision(&r.sh.model, ID)
	status, begun := feed(r, full = true, broken = true)
	if !testing.expect(t, begun && status == .Failed, "the read was not refused", loc = loc) {return false}
	testing.expect(t, !published(r, before, status, begun), loc = loc)
	testing.expect_value(t, appmodel.model_revision(&r.sh.model, ID), before, loc = loc)
	health, found := appmodel.model_health(&r.sh.model, ID)
	return testing.expect(t, found && health.failed, "the failure is not told", loc = loc)
}

@(private = "file")
draw :: proc(t: ^testing.T, r: ^Rig) {
	pixels, err := appshell.shell_capture(r.sh, 1380, 840, 1)
	testing.expect_value(t, err, paint.Error.None)
	paint.release(&pixels)
}

@(private = "file")
capture :: proc(t: ^testing.T, r: ^Rig, width, height: f64) {
	pixels, err := appshell.shell_capture(r.sh, width, height, 1)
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

// The oldest queued action, finished with code. False and nothing finished when
// none is queued.
@(private = "file")
answer :: proc(r: ^Rig, code: Act_Code) -> (appmodel.Action, bool) {
	action, ok := appmodel.hub_begin_action(r.hub)
	if !ok {return {}, false}
	appmodel.hub_finish_action(r.hub, action, u8(code))
	turn(r)
	return action, true
}

@(private = "file")
answered :: proc(t: ^testing.T, r: ^Rig, code: Act_Code, loc := #caller_location) -> (appmodel.Action, bool) {
	action, ok := answer(r, code)
	return action, testing.expect(t, ok, "no queued action", loc = loc)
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
	if !fed(t, &r) {return}
	draw(t, &r)
	testing.expect_value(t, state_of(&r).topic, key_of("topic:a"))
	testing.expect(t, drawn(&r, "in a") && !drawn(&r, "in b"))
	press(&r, 300, 64 + 44 + 22)
	draw(t, &r)
	testing.expect_value(t, state_of(&r).topic, key_of("topic:b"))
	testing.expect(t, drawn(&r, "in b") && !drawn(&r, "in a"))
	_, injected := inject_at(&f.topics, 0, Topic_In{id = "topic:new"})
	if !testing.expect(t, injected == nil && len(f.topics) == 3) {return}
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect_value(t, state_of(&r).topic, key_of("topic:b"))
	testing.expect_value(t, state_of(&r).topic_index, 2)
	testing.expect(t, drawn(&r, "in b"))
	pop(&f.topics) // topic:b
	pop(&f.board)
	if !fed(t, &r, full = true) {return}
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
	if !fed(t, &r) {return}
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
	second, second_ok := answered(t, &r, .Done)
	if !second_ok {return}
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
			action, action_ok := answered(t, &r, code)
			if !action_ok {return}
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
		action, action_ok := answered(t, &r, c.code)
		if !action_ok {return}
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
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect(t, !drawn(&r, ASK_ONE))
	testing.expect(t, !drawn(&r, "Cancel task"))
	f.agents[0].state = .Running
	if !fed(t, &r, full = true) {return}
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

	// The other topic is picked and the old scene is still there: its agent and
	// its task are not picked into it, and nothing is asked. Line 4 is the task.
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y) // Keep
	for line in ([]int{1, 4}) {
		draw(t, &r)
		press(&r, 300, 64 + 22)
		draw(t, &r)
		press(&r, LINE_X, line_y(1))
		draw(t, &r)
		if !testing.expect(t, drawn(&r, "Cancel task")) {return}
		press(&r, 300, 64 + 44 + 22)
		press(&r, LINE_X, line_y(line))
		press(&r, RIGHT_X, BAR_Y)
		testing.expect_value(t, state_of(&r).topic, key_of("topic:zeta"))
		testing.expect_value(t, state_of(&r).picked, Picked{})
		testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
		testing.expect_value(t, r.hub.queued, 0)
	}
	// Events that name the other topic's agent on a drawn frame arm nothing.
	draw(t, &r)
	send(&r, {kind = .Click, target = {KIND_AGENT, key_of("agent-1")}})
	send(&r, {kind = .Click, target = {KIND_CANCEL, key_of("agent-1")}})
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	// Back, a fresh selection is confirmed once.
	draw(t, &r)
	press(&r, 300, 64 + 22)
	draw(t, &r)
	press(&r, LINE_X, line_y(1))
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, ASK_ONE))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, action_ok := answered(t, &r, .Done)
	if !action_ok {return}
	testing.expect_value(t, action.key, key_of("agent-1"))

	// A reorder within the topic keeps the question; lines are header, agent-2,
	// agent-1.
	draw(t, &r)
	press(&r, LINE_X, line_y(1))
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	f.agents[0], f.agents[1] = f.agents[1], f.agents[0]
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Ready)
	testing.expect(t, drawn(&r, ASK_ONE))
	// The same working ID now belongs to zeta: the question of side goes, and
	// neither Return nor a click where Yes was asks for anything.
	f.agents[1].topic = "topic:zeta"
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect(t, !drawn(&r, ASK_ONE))
	key(&r, window.KEY_RETURN)
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	// A fresh selection on zeta cancels once.
	draw(t, &r)
	press(&r, 300, 64 + 44 + 22)
	draw(t, &r)
	press(&r, LINE_X, line_y(1))
	draw(t, &r)
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Cancel the codex task of zeta (agent agent-1)?"))
	press(&r, LEFT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 1)
	moved, moved_ok := answered(t, &r, .Done)
	if !moved_ok {return}
	testing.expect_value(t, moved.key, key_of("agent-1"))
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
	if !fed(t, &r) {return}
	draw(t, &r)
	// Capture each verb, refresh to its opposite, then release with and
	// without a redraw. Neither old target may post the new action.
	for redraw in ([]bool{false, true}) {
		for initial in ([]tp.Lifecycle{.Active, .Paused}) {
			f.topics[0].life = initial
			if !fed(t, &r, full = true) {return}
			draw(t, &r)
			before := ui.window_pick(&r.sh.scene, {f32(RIGHT_X), f32(EDIT_Y)}).id
			appshell.shell_pointer(r.sh, {kind = .Down, x = RIGHT_X, y = EDIT_Y})
			f.topics[0].life = .Paused if initial == .Active else .Active
			if !fed(t, &r, full = true) {return}
			view := appshell.View{shell = r.sh, section = 0}
			data, valid := data_of(&view)
			if !testing.expect(t, valid) {return}
			at := state_of(&r).topic_index
			if !testing.expect(t, at >= 0 && at < len(data.topics)) {return}
			testing.expect_value(t, data.topics[at].life, f.topics[0].life)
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
			action, action_ok := answered(t, &r, .Done)
			if !action_ok {return}
			wanted := VERB_RESUME if initial == .Active else VERB_PAUSE
			testing.expect_value(t, action.verb, wanted)
			testing.expect_value(t, action.key, key_of("topic:side"))
		}
	}
	f.topics[0].life = .Snoozed
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	press(&r, RIGHT_X, EDIT_Y)
	snoozed, snoozed_ok := answered(t, &r, .Not_Due)
	if !snoozed_ok {return}
	testing.expect_value(t, snoozed.verb, VERB_RESUME)
	f.topics[0].life = .Active
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	appshell.shell_pointer(r.sh, {kind = .Down, x = RIGHT_X, y = EDIT_Y})
	f.topics[0].life = .Settled
	if !fed(t, &r, full = true) {return}
	appshell.shell_pointer(r.sh, {kind = .Up, x = RIGHT_X, y = EDIT_Y})
	testing.expect_value(t, r.hub.queued, 0)
	f.topics[0].life = .Active
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "Pause topic"))
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 1)
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 1)
	action, ok := appmodel.hub_begin_action(r.hub)
	if !testing.expect(t, ok) {return}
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
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "Resume topic") && !drawn(&r, "Pause topic"))
	press(&r, RIGHT_X, EDIT_Y)
	resumed, resumed_ok := answered(t, &r, .Done)
	if !resumed_ok {return}
	testing.expect_value(t, resumed.verb, VERB_RESUME)
	draw(t, &r)
	testing.expect(t, drawn(&r, "The topic is active."))

	for life in ([]tp.Lifecycle{.Settled, .Archived}) {
		f.topics[0].life = life
		if !fed(t, &r, full = true) {return}
		draw(t, &r)
		testing.expect(t, !drawn(&r, "Pause topic") && !drawn(&r, "Resume topic"))
		press(&r, RIGHT_X, EDIT_Y)
		testing.expect_value(t, r.hub.queued, 0)
	}
	// Seen only on the board, so not in the topic store.
	pop(&f.topics)
	if !testing.expect(t, added(&f.board, Task_In{id = 1, topic = "topic:side", title = "t", kind = .Task, status = .Todo})) {return}
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Pause topic") && !drawn(&r, "Resume topic"))
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 0)
	late_edit(t)
	cut_edit(t)
}

// Narrow or low, the header does not hold the whole button, so there is none:
// at 580 wide it would lie across topic row 0.
@(private = "file")
cut_edit :: proc(t: ^testing.T) {
	Case :: struct {
		life: tp.Lifecycle,
		verb: u8,
	}
	for c in ([]Case{{.Active, VERB_PAUSE}, {.Paused, VERB_RESUME}}) {
		f: Fake
		defer fake_done(&f)
		if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:side", life = .Active}, Topic_In{id = "topic:zeta", life = c.life})) {return}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		if !fed(t, &r) {return}
		draw(t, &r)
		press(&r, 300, 64 + 44 + 22)
		draw(t, &r)

		capture(t, &r, 580, 840)
		testing.expect_value(t, targets(&r, KIND_PAUSE) + targets(&r, KIND_RESUME), 0)
		press(&r, 450, EDIT_Y)
		testing.expect_value(t, state_of(&r).topic, key_of("topic:side"))
		testing.expect_value(t, r.hub.queued, 0)

		draw(t, &r)
		press(&r, 300, 64 + 44 + 22)
		// The header is cut at y 80, the button starts at 76.
		capture(t, &r, 1380, 136)
		testing.expect_value(t, targets(&r, KIND_PAUSE) + targets(&r, KIND_RESUME), 0)
		press(&r, RIGHT_X, 78)
		testing.expect_value(t, r.hub.queued, 0)

		draw(t, &r)
		press(&r, RIGHT_X, EDIT_Y)
		if !testing.expect_value(t, r.hub.queued, 1) {return}
		action, ok := answered(t, &r, .Done)
		if !ok {return}
		testing.expect_value(t, action.verb, c.verb)
		testing.expect_value(t, action.key, key_of("topic:zeta"))
	}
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
	if !fed(t, &r) {return}
	draw(t, &r)
	for code in ([]Act_Code{.Done, .Busy}) {
		press(&r, 300, 64 + 22)
		draw(t, &r)
		press(&r, RIGHT_X, EDIT_Y)
		testing.expect_value(t, r.hub.queued, 1)
		press(&r, 300, 64 + 44 + 22)
		draw(t, &r)
		action, action_ok := answered(t, &r, code)
		if !action_ok {return}
		testing.expect_value(t, action.key, key_of("topic:side"))
		draw(t, &r)
		testing.expect_value(t, state_of(&r).note_n, 0)
		testing.expect_value(t, state_of(&r).edit_ticket, u64(0))
	}
	// A fresh edit on the other topic works and is reported there.
	press(&r, RIGHT_X, EDIT_Y)
	action, action_ok := answered(t, &r, .Done)
	if !action_ok {return}
	testing.expect_value(t, action.key, key_of("topic:zeta"))
	draw(t, &r)
	testing.expect(t, drawn(&r, "The topic is paused."))
	// The topic goes away and another is selected: its note goes with it.
	pop(&f.topics)
	if !fed(t, &r, full = true) {return}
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
	if !fed(t, &r) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "first") && !drawn(&r, "Not enough memory."))
	f.board[0].title = "second"
	if !refused(t, &r) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "Not enough memory.") && drawn(&r, "first"))
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Not enough memory.") && drawn(&r, "second"))
	f.board[0].title = "third"
	if !refused(t, &r) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "Not enough memory.") && drawn(&r, "second"))
	// A read with nothing new ends the problem and brings no rows.
	held := appmodel.model_revision(&r.sh.model, ID)
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	if !testing.expect(t, ok) {return}
	appmodel.read_complete(r.hub, 0, snapshot, draft, .Unchanged, {})
	turn(&r)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Not enough memory.") && drawn(&r, "second"))
	testing.expect_value(t, appmodel.model_revision(&r.sh.model, ID), held)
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
	if !fed(t, &r) {return}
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
	if !fed(t, &r) {return}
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
	if !fed(t, &r, full = true) {return}
	draw(t, &r)
	testing.expect_value(t, targets(&r, KIND_TOPIC), 17)
	testing.expect_value(t, targets(&r, KIND_TASK), 20)
	testing.expect_value(t, len(ui.window_commands(&r.sh.scene)), commands)
	testing.expect_value(t, r.sh.frame.label_count, labels)

	// The arrow keys stand on the line they go to: a walk over 1000 tasks and
	// back looks at one line a key, and at the header once each way. The first
	// publication is not steady work and is not counted.
	if !testing.expect(t, fill_large(&f, 1, 1000, a)) {return}
	if !fed(t, &r, full = true) {return}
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
	arrow_at_an_end_redraws(t)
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
	if !fed(t, &r) {return}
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
		if !testing.expect(t, ok && data != nil) {return}
		if !testing.expect(t, s.topic_index >= 0 && s.topic_index < len(data.topics)) {return}
		lines := data.topics[s.topic_index].lines
		if !testing.expect(t, s.picked_line >= 0 && s.picked_line < len(lines)) {return}
		testing.expect_value(t, line_key(data, lines[s.picked_line]), s.picked.key)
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
	if !fed(t, &r) {return}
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

@(private)
Failing :: struct {
	backing: mem.Allocator,
	left:    int, // allocations that still succeed
	failed:  bool,
}

@(private)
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
		if !testing.expect_value(t, status, appmodel.Read_Status.Published) {return}
		if !testing.expect(t, draft.data != nil && draft.type == typeid_of(Data)) {return}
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

// Refused setup makes no dependent call, publishes nothing and finishes no
// action; a real ticket is finished once.
@(test)
refused_setup_does_nothing :: proc(t: ^testing.T) {
	// A seed that cannot grow, at its first list and after it.
	for allowed in 0 ..< 2 {
		// lifetime: short outlives the fixture, which the defer releases.
		short := Failing{backing = context.allocator, left = allowed}
		a := mem.Allocator{procedure = failing_proc, data = &short}
		f: Fake
		defer fake_done(&f)
		f.topics = make([dynamic]Topic_In, a)
		f.board = make([dynamic]Task_In, a)
		f.agents = make([dynamic]Agent_In, a)
		testing.expect(t, !seed_fake(&f))
		testing.expect(t, short.failed)
		testing.expect_value(t, len(f.agents), 0)
		testing.expect_value(t, f.calls, [Part]int{})
	}
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, seed_fake(&f)) {return}
	// An open that fails.
	none := Failing{backing = context.allocator}
	closed: Rig
	testing.expect(t, !rig_open(&closed, &f, mem.Allocator{procedure = failing_proc, data = &none}))
	testing.expect(t, none.failed && closed.hub == nil && closed.reader == nil)
	testing.expect_value(t, f.calls, [Part]int{})

	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	// A first snapshot that cannot be begun reads and publishes nothing.
	held := r.hub.allocator
	refusing := Failing{backing = context.allocator}
	r.hub.allocator = {procedure = failing_proc, data = &refusing}
	status, begun := feed(&r)
	r.hub.allocator = held
	testing.expect(t, !begun && refusing.failed)
	testing.expect(t, !published(&r, 0, status, begun))
	testing.expect_value(t, appmodel.model_revision(&r.sh.model, ID), u64(0))
	testing.expect_value(t, f.calls, [Part]int{})
	testing.expect(t, r.hub.pending[0] == nil && r.sh.model.current[0] == nil)
	// Nothing was published, so the place of "Pause topic" posts nothing.
	draw(t, &r)
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 0)
	// A read that begins and cannot fill its draft: refused by the same rule.
	if !refused(t, &r) {return}
	testing.expect(t, r.sh.model.current[0] == nil)
	draw(t, &r)
	testing.expect(t, drawn(&r, "Not enough memory.") && !drawn(&r, "Write"))
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 0)

	// Nothing queued: nothing is finished.
	_, got := answer(&r, .Done)
	testing.expect(t, !got)
	testing.expect_value(t, r.hub.running, 0)
	testing.expect_value(t, r.hub.outcome_count, 0)

	if !fed(t, &r) {return}
	draw(t, &r)
	press(&r, RIGHT_X, EDIT_Y)
	if !testing.expect_value(t, r.hub.queued, 1) {return}
	action, ok := answered(t, &r, .Done)
	if !ok {return}
	testing.expect_value(t, action.verb, VERB_PAUSE)
	_, again := answer(&r, .Done)
	testing.expect(t, !again)
	testing.expect_value(t, r.hub.running, 0)
	testing.expect_value(t, r.hub.queued, 0)
	testing.expect_value(t, state_of(&r).edit_ticket, u64(0))
	draw(t, &r)
	testing.expect(t, drawn(&r, "The topic is paused."))
}

@(private = "file")
NO_TOPICS :: "No topics yet. Create one with: noko topic create <slug>"
@(private = "file")
NO_TASKS :: "No tasks yet. Add one with: noko board create --topic <slug> --title <title>"

@(private = "file")
partial_badge :: proc(r: ^Rig) -> (partial: bool, title: string) {
	return r.sh.candidate.partial, string(r.sh.candidate.title[:r.sh.candidate.title_n])
}

// A listed topic while the board was never read: no empty hint and no count of
// tasks until it was.
@(test)
unread_board_claims_no_tasks :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:a", life = .Active})) {return}
	f.results[.Board] = .Busy
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	if !fed(t, &r) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "Loading tasks…") && !drawn(&r, NO_TASKS))
	testing.expect(t, drawn(&r, "1+ topics, 0 agents working"))
	testing.expect(t, drawn(&r, "Tasks not read yet") && !drawn(&r, "No open tasks"))

	f.results[.Board] = .Read
	if !fed(t, &r) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, NO_TASKS) && !drawn(&r, "Loading tasks…"))
	testing.expect(t, drawn(&r, "1 topic, 0 open tasks, 0 agents working"))
	testing.expect(t, drawn(&r, "No open tasks"))
}

// No topic so far and a part that failed: no claim that there is none.
@(test)
failed_parts_claim_no_emptiness :: proc(t: ^testing.T) {
	Case :: struct {
		failed: bit_set[Part],
		totals: string,
		badge:  string,
	}
	cases := [?]Case {
		{{.Agents}, "0 open tasks", "Noko 0+"},
		{{.Board}, "0 agents working", "Noko"},
		{{.Topics, .Board}, "0 agents working", "Noko"},
		{{.Topics, .Board, .Agents}, "", "Noko 0+"},
	}
	for c in cases {
		f: Fake
		defer fake_done(&f)
		for part in c.failed {f.results[part] = .Failed}
		f.why = "the data is damaged."
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		if !fed(t, &r) {return}
		draw(t, &r)
		testing.expect(t, !drawn(&r, NO_TOPICS) && !drawn(&r, "Loading topics…"))
		testing.expect(t, !drawn(&r, "0 topics, 0 open tasks, 0 agents working"))
		if c.totals != "" {testing.expect(t, drawn(&r, c.totals), c.totals)}
		partial, title := partial_badge(&r)
		testing.expect_value(t, partial, .Agents in c.failed)
		testing.expect_value(t, title, c.badge)

		// Recovered to empty: now it is said.
		f.results = {}
		if !fed(t, &r) {return}
		draw(t, &r)
		testing.expect(t, drawn(&r, NO_TOPICS))
		testing.expect(t, drawn(&r, "0 topics, 0 open tasks, 0 agents working"))
		partial, title = partial_badge(&r)
		testing.expect(t, !partial)
		testing.expect_value(t, title, "Noko")
	}
}

// Before its first data the screen's share of the badge is unknown, whatever
// another screen adds.
@(test)
absent_snapshot_is_partial :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	r: Rig
	if !testing.expect(t, rig_open(&r, &f, second = true)) {return}
	defer rig_close(&r)
	if !refused(t, &r) {return}
	_, has_data := appmodel.model_data(&r.sh.model, ID, Data)
	testing.expect(t, !has_data)
	testing.expect_value(t, r.sh.candidate.badge, 2)
	partial, title := partial_badge(&r)
	testing.expect(t, partial)
	testing.expect_value(t, title, "Noko 2+")

	if !fed(t, &r) {return}
	health, found := appmodel.model_health(&r.sh.model, ID)
	testing.expect(t, found && !health.failed)
	testing.expect_value(t, r.sh.candidate.badge, 2)
	partial, title = partial_badge(&r)
	testing.expect(t, !partial)
	testing.expect_value(t, title, "Noko 2")
}

// A refresh that fails keeps what was read before. An empty list kept that way
// invites nobody to create what may be there by now.
@(test)
stale_parts_invite_nothing :: proc(t: ^testing.T) {
	problems := [Part]string {
		.Topics = "Topics: the data is damaged.",
		.Board  = "Task board: the data is damaged.",
		.Agents = "Agent tasks: the data is damaged.",
	}
	for text, part in problems {
		// No topic at all, then one listed topic without a line.
		for listed in ([]bool{false, true}) {
			f: Fake
			defer fake_done(&f)
			f.why = "the data is damaged."
			if listed {
				if !testing.expect(t, added(&f.topics, Topic_In{id = "topic:side", title = "Side", life = .Active})) {return}
			}
			hint := NO_TASKS if listed else NO_TOPICS
			r: Rig
			if !testing.expect(t, rig_open(&r, &f)) {return}
			defer rig_close(&r)
			if !fed(t, &r) {return}
			draw(t, &r)
			testing.expect(t, drawn(&r, hint), text)

			f.results[part] = .Failed
			if !fed(t, &r, full = true) {return}
			draw(t, &r)
			testing.expect(t, drawn(&r, text), text)
			// The task hint rests on the board and the agent tasks alone.
			testing.expect_value(t, drawn(&r, hint), listed && part == .Topics)
			testing.expect(t, !listed || drawn(&r, "Side"), text)

			f.results = {}
			if !fed(t, &r, full = true) {return}
			draw(t, &r)
			testing.expect(t, drawn(&r, hint) && !drawn(&r, text), text)
		}
	}
}

// The only topic is on the board: it appears once the board is read, and a row
// whose topic store was not read does not say it is missing from it.
@(test)
unlisted_topic_after_failures :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.board, Task_In{id = 1, topic = "topic:u", title = "t", kind = .Task, status = .Todo})) {return}
	f.results[.Board], f.why = .Failed, "the data is damaged."
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	if !fed(t, &r) {return}
	draw(t, &r)
	testing.expect(t, !drawn(&r, NO_TOPICS) && !drawn(&r, "t"))

	f.results = {}
	if !fed(t, &r) {return}
	draw(t, &r)
	testing.expect(t, drawn(&r, "topic:u, not in the topic store") && drawn(&r, "t"))

	f.results[.Topics] = .Failed
	cold: Rig
	if !testing.expect(t, rig_open(&cold, &f)) {return}
	defer rig_close(&cold)
	if !fed(t, &cold) {return}
	draw(t, &cold)
	testing.expect(t, drawn(&cold, "topic:u, topic store not read") && drawn(&cold, "t"))

	// A failed refresh of a read part keeps its rows and its totals.
	f.results = {}
	if !fed(t, &cold, full = true) {return}
	f.results[.Board] = .Failed
	touch(&f, .Board)
	if !fed(t, &cold) {return}
	draw(t, &cold)
	testing.expect(t, drawn(&cold, "t") && drawn(&cold, "1 topic, 1 open task, 0 agents working"))
	testing.expect(t, drawn(&cold, "Task board: the data is damaged."))
}

// Agents past the topic cap take no menu place from one that can be shown.
@(test)
menu_offers_what_it_can_show :: proc(t: ^testing.T) {
	names: virtual.Arena
	if virtual.arena_init_growing(&names) != nil {testing.fail_now(t, "no arena")}
	defer virtual.arena_destroy(&names)
	hidden := [5]string{"topic:x0", "topic:x1", "topic:x2", "topic:x3", "topic:x4"}
	ids := [5]string{"h0", "h1", "h2", "h3", "h4"}
	for seen in ([]bool{true, false}) {
		f: Fake
		defer fake_done(&f)
		if !testing.expect(t, fill_large(&f, 256, 0, virtual.arena_allocator(&names))) {return}
		for id, i in ids {
			if !testing.expect(t, added(&f.agents, Agent_In{id = id, topic = hidden[i], state = .Running})) {return}
		}
		if seen {
			if !testing.expect(t, added(&f.agents, Agent_In{id = "seen", topic = "topic:t0", state = .Running})) {return}
		}
		r: Rig
		if !testing.expect(t, rig_open(&r, &f)) {return}
		defer rig_close(&r)
		if !fed(t, &r) {return}
		testing.expect_value(t, r.sh.candidate.badge, 6 if seen else 5)
		if !testing.expect_value(t, r.sh.candidate.count, 1 if seen else 0) {continue}
		if !seen {continue}
		testing.expect_value(t, r.sh.candidate.rows[0].key, key_of("seen"))
		s := state_of(&r)
		send(&r, {kind = .Open_Key, open = key_of("h0")})
		testing.expect_value(t, s.picked.key, u64(0))
		send(&r, {kind = .Open_Key, open = r.sh.candidate.rows[0].key})
		testing.expect_value(t, s.topic, key_of("topic:t0"))
		testing.expect_value(t, s.picked, Picked{.Agent, key_of("seen")})
		testing.expect_value(t, s.focus, Focus.Lines)
		testing.expect_value(t, s.picked_line, 1)
	}
	// The second of two entries with one ID has no key and no menu place.
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, added(&f.agents, Agent_In{id = "twin", topic = "topic:side", state = .Running}, Agent_In{id = "twin", topic = "topic:side", state = .Running})) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	if !fed(t, &r) {return}
	testing.expect_value(t, r.sh.candidate.badge, 2)
	testing.expect_value(t, r.sh.candidate.count, 1)
}

@(private = "file")
SAMPLES :: 7

// Rows read by each forced build: still, after a scroll step each way, after an
// arrow each way in the lines and in the topics. last starts at the end of both
// lists. The topic list is 720 points high and 44 a row, the lines 664 and 32:
// 17 and 21 rows at either end, one more of each at most in between.
@(private = "file")
work_of :: proc(t: ^testing.T, topics, tasks: int, last: bool) -> (out: [SAMPLES]int, ok: bool) {
	names: virtual.Arena
	if !testing.expect(t, virtual.arena_init_growing(&names) == nil) {return}
	defer virtual.arena_destroy(&names)
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fill_large(&f, topics, tasks, virtual.arena_allocator(&names))) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	if !fed(t, &r) {return}
	draw(t, &r)
	s := state_of(&r)
	away, back: u16 = window.KEY_DOWN, window.KEY_UP
	if last {away, back = back, away}
	key(&r, window.KEY_TAB)
	if last {s.lines.offset, s.topics.offset = 1 << 40, 1 << 40}
	// Picks the first line, or with nothing picked and Up the last one.
	key(&r, window.KEY_UP if last else window.KEY_DOWN)
	draw(t, &r)

	sample :: proc(t: ^testing.T, r: ^Rig, out: ^[SAMPLES]int, at: int) {
		r.sh.dirty = true
		draw(t, r)
		s := state_of(r)
		out[at], s.draws = s.draws, 0
	}
	s.draws = 0
	sample(t, &r, &out, 0)
	for dy, i in ([]f64{-90, 90}) {
		appshell.shell_scroll(r.sh, {x = 300, y = 300, dy = dy, precise = true})
		appshell.shell_scroll(r.sh, {x = 700, y = 300, dy = dy, precise = true})
		sample(t, &r, &out, 1 + i)
	}
	key(&r, away)
	sample(t, &r, &out, 3)
	key(&r, back)
	sample(t, &r, &out, 4)

	key(&r, window.KEY_TAB)
	if last {
		s.topics.offset = 1 << 40
		draw(t, &r)
		press(&r, 300, 762) // the bottom row: the last topic
		draw(t, &r)
		testing.expect_value(t, s.topic, key_of(fmt.tprintf("topic:t%d", topics - 1)))
	} else {
		s.topics.offset = 0
		draw(t, &r)
	}
	s.draws = 0
	for code, i in ([]u16{away, back}) {
		s.visits = 0
		key(&r, code)
		testing.expect(t, s.visits <= 1)
		sample(t, &r, &out, 5 + i)
	}
	return out, true
}

// A build, a scroll step and an arrow cost the rows on screen, not the topics or
// the tasks.
@(test)
work_follows_view :: proc(t: ^testing.T) {
	for last in ([]bool{false, true}) {
		small, small_ok := work_of(t, 100, 100, last)
		large, large_ok := work_of(t, 256, 4096, last)
		if !testing.expect(t, small_ok && large_ok) {return}
		testing.expect_value(t, large, small)
		testing.expect_value(t, large[0], 17 + 21)
		for reads in large {testing.expect(t, reads <= 18 + 22)}
	}
}

// An arrow at an end of either list brings its row back into view without
// moving the selection, so it has to redraw. 100 topics of 44 in a list 720
// high end at 4400 - 720 = 3680. The lines are a header and 100 tasks of 32 in
// a list 664 high: the last starts the view at 3232 - 664 = 2568, the first
// task at 32, below its header.
@(private = "file")
arrow_at_an_end_redraws :: proc(t: ^testing.T) {
	strings_arena: virtual.Arena
	if virtual.arena_init_growing(&strings_arena) != nil {testing.fail_now(t, "no arena")}
	defer virtual.arena_destroy(&strings_arena)
	a := virtual.arena_allocator(&strings_arena)
	f: Fake
	defer fake_done(&f)
	if !testing.expect(t, fill_large(&f, 100, 100, a)) {return}
	r: Rig
	if !testing.expect(t, rig_open(&r, &f)) {return}
	defer rig_close(&r)
	if !fed(t, &r) {return}
	draw(t, &r)
	s := state_of(&r)

	// The lines of the first topic, then the topics.
	for lines in ([2]bool{true, false}) {
		// TAB goes to the lines and then back.
		key(&r, window.KEY_TAB)
		list := &s.lines if lines else &s.topics
		x: f64 = 700 if lines else 300
		for last in ([2]bool{false, true}) {
			code: u16 = window.KEY_DOWN if last else window.KEY_UP
			near, far: i64
			if lines {
				near = 2568 * 64 if last else 32 * 64
				far = 0 if last else 2568 * 64
			} else {
				near = 3680 * 64 if last else 0
				far = 0 if last else 3680 * 64
			}
			for _ in 0 ..< 100 {key(&r, code)}
			appshell.shell_scroll(r.sh, {x = x, y = 400, dy = 100000 if last else -100000, precise = true})
			draw(t, &r)
			testing.expect(t, !r.sh.dirty)
			testing.expect_value(t, list.offset, far)
			picked, topic := s.picked, s.topic
			key(&r, code)
			testing.expect(t, r.sh.dirty)
			testing.expect_value(t, s.picked, picked)
			testing.expect_value(t, s.topic, topic)
			testing.expect_value(t, list.offset, near)
			draw(t, &r)
			key(&r, code)
			testing.expect(t, !r.sh.dirty)
		}
	}
}
