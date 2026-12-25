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
	reader, opened := reader_open(store_of(f), "/home", context.allocator)
	testing.expect(t, opened)
	r.reader = reader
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

// What the worker and one turn of the main thread do.
@(private = "file")
feed :: proc(t: ^testing.T, r: ^Rig, full := false) {
	snapshot, draft, ok := appmodel.snapshot_begin(r.hub)
	testing.expect(t, ok)
	problem: appmodel.Problem
	if reader_read(r.reader, full, nil, &draft, &problem) == .Published {
		appmodel.hub_publish(r.hub, 0, snapshot, draft)
	} else {
		appmodel.snapshot_free(snapshot, r.hub.allocator)
	}
	turn(r)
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
	append(&f.topics, Topic_In{id = "topic:a"}, Topic_In{id = "topic:b"})
	append(
		&f.board,
		Task_In{id = 1, topic = "topic:a", title = "in a", kind = .Task, status = .Todo},
		Task_In{id = 2, topic = "topic:b", title = "in b", kind = .Task, status = .Todo},
	)
	r: Rig
	rig_open(t, &r, &f)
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

@(test)
cancel_flow :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	// Listed, so that the detail header has its Pause button.
	append(&f.topics, Topic_In{id = "topic:side", life = .Active})
	append(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", agent = .Codex, state = .Running})
	append(&f.board, Task_In{id = 3, topic = "topic:side", title = "Write", kind = .Task, status = .Todo})
	r: Rig
	rig_open(t, &r, &f)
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
	testing.expect(t, drawn(&r, "Cancel the codex task of side?"))
	refuses_hidden_prompt(t, &r, "Yes, cancel")
	// A low window must not print the screen's other text across the question,
	// nor leave the Pause button in the bar.
	testing.expect_value(t, barcheck.low_windows(r.sh, r.hub, &state_of(&r).prompt_drawn, "Cancel the codex task of side?", "Yes, cancel", "Keep running", {KIND_YES, KIND_KEEP}), "")
	draw_narrow(t, &r)
	press(&r, NARROW_RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	testing.expect_value(t, r.hub.queued, 0)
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
		testing.expect(t, drawn(&r, "Cancel the codex task of side?"))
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
	testing.expect(t, !drawn(&r, "Cancel the codex task of side?"))
	testing.expect(t, !drawn(&r, "Cancel task"))
	f.agents[0].state = .Running
	feed(t, &r, full = true)
	draw(t, &r)
	// Another row is picked: lines are header, agent, header, task.
	press(&r, RIGHT_X, BAR_Y)
	draw(t, &r)
	press(&r, LINE_X, line_y(3))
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
	append(&f.topics, Topic_In{id = "topic:side", life = .Active})
	r: Rig
	rig_open(t, &r, &f)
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
	append(&f.board, Task_In{id = 1, topic = "topic:side", title = "t", kind = .Task, status = .Todo})
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Pause topic") && !drawn(&r, "Resume topic"))
	press(&r, RIGHT_X, EDIT_Y)
	testing.expect_value(t, r.hub.queued, 0)
}

@(test)
double_click_is_safe :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	append(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", agent = .Codex, state = .Running})
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	press(&r, LINE_X, line_y(1))
	draw(t, &r)
	// Two clicks before anything is drawn.
	press(&r, RIGHT_X, BAR_Y)
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, r.hub.queued, 0)
	draw(t, &r)
	// The same place now keeps the task.
	press(&r, RIGHT_X, BAR_Y)
	testing.expect_value(t, state_of(&r).confirm.phase, decide.Confirm_Phase.Idle)
	draw(t, &r)
	testing.expect(t, !drawn(&r, "Cancel the codex task of side?"))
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

@(private = "file")
fill_large :: proc(f: ^Fake, topics, tasks: int, a: mem.Allocator) {
	clear(&f.topics)
	clear(&f.board)
	for i in 0 ..< topics {
		append(&f.topics, Topic_In{id = fmt.aprintf("topic:t%d", i, allocator = a)})
	}
	for i in 0 ..< tasks {
		append(&f.board, Task_In{id = u64(i + 1), topic = "topic:t0", title = "task", kind = .Task, status = .Todo})
	}
}

@(test)
visible_only :: proc(t: ^testing.T) {
	strings_arena: virtual.Arena
	if virtual.arena_init_growing(&strings_arena) != nil {testing.fail_now(t, "no arena")}
	defer virtual.arena_destroy(&strings_arena)
	a := virtual.arena_allocator(&strings_arena)
	f: Fake
	defer fake_done(&f)
	fill_large(&f, 256, 4096, a)
	r: Rig
	rig_open(t, &r, &f)
	defer rig_close(&r)
	feed(t, &r)
	draw(t, &r)
	testing.expect_value(t, targets(&r, KIND_TOPIC), 17)
	testing.expect_value(t, targets(&r, KIND_TASK), 20) // 21 lines, one is the header
	commands, labels := len(ui.window_commands(&r.sh.scene)), r.sh.frame.label_count
	fill_large(&f, 100, 100, a)
	feed(t, &r, full = true)
	draw(t, &r)
	testing.expect_value(t, targets(&r, KIND_TOPIC), 17)
	testing.expect_value(t, targets(&r, KIND_TASK), 20)
	testing.expect_value(t, len(ui.window_commands(&r.sh.scene)), commands)
	testing.expect_value(t, r.sh.frame.label_count, labels)
}

@(test)
keys :: proc(t: ^testing.T) {
	f: Fake
	defer fake_done(&f)
	append(&f.topics, Topic_In{id = "topic:a"}, Topic_In{id = "topic:b"})
	append(
		&f.board,
		Task_In{id = 1, topic = "topic:a", title = "x", kind = .Task, status = .Todo},
		Task_In{id = 2, topic = "topic:a", title = "y", kind = .Task, status = .Done},
	)
	r: Rig
	rig_open(t, &r, &f)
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
	append(&f.topics, Topic_In{id = "topic:other"}, Topic_In{id = "topic:side"})
	ids := [7]string{"a1", "a2", "a3", "a4", "a5", "a6", "a7"}
	for id in ids {
		append(&f.agents, Agent_In{id = id, topic = "topic:side", agent = .Codex, state = .Running})
	}
	r: Rig
	rig_open(t, &r, &f)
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
	append(&f.agents, Agent_In{id = "agent-1", topic = "topic:side", reason = "r", working_dir = "/w", state = .Running})
	append(&f.board, Task_In{id = 3, public = "p", topic = "topic:side", title = "Write", kind = .Task, status = .Todo})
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
