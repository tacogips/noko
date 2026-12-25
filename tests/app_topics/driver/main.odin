#+build darwin
// Driver of tests/app_topics/check.py. Every mode prints one JSON object per
// line and judges nothing: the expected values are in check.py. No window is
// ever shown, no menu is opened and HOME must lie below the given scratch
// folder.
//
// usage: driver pixels|topics|empty SCRATCH
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import topics_screen "../../../odin/appscreens/topics"
import appservice "../../../odin/appservice"
import appshell "../../../odin/appshell"
import delegate "../../../odin/delegate"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"

WAIT :: 30 * time.Second

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return fail("usage: driver pixels|topics|empty SCRATCH")}
	home := string(posix.getenv("HOME"))
	below := strings.concatenate({args[1], "/"}, context.temp_allocator)
	if !strings.has_prefix(home, below) {return fail("HOME is not below the scratch folder")}
	switch args[0] {
	case "pixels": return pixels()
	case "topics": return topics(home)
	case "empty": return empty(home)
	}
	return fail("unknown mode")
}

// ---- pixels ------------------------------------------------------------------

nap :: proc(user: rawptr, wait_ms: int) -> bool {
	time.sleep(time.Millisecond)
	return true
}

// Publishes topics topics and tasks board tasks, all of the first topic and all
// in one lane.
publish :: proc(hub: ^appmodel.Hub, topics, tasks: int) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	a := draft.allocator
	data, made := appmodel.draft_new(&draft, topics_screen.Data)
	stored, serr := make([]topics_screen.Topic_In, topics, a)
	board, berr := make([]topics_screen.Task_In, tasks, a)
	if !made || serr != nil || berr != nil {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	for &t, i in stored {
		t = {id = fmt.aprintf("topic:t%d", i, allocator = a), life = .Active}
	}
	for &t, i in board {
		t = {id = u64(i + 1), topic = "topic:t0", title = "task", kind = .Task, status = .Todo}
	}
	if !topics_screen.assemble(data, stored, board, nil, false, a, a) {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	// Every part is given here, as after a first read of all three.
	data.known = {.Topics, .Board, .Agents}
	appmodel.hub_publish(hub, 0, snapshot, draft)
	return true
}

// Channel order is BGRA.
pixel :: proc(p: ^paint.Pixels, x, y: int) -> [4]u8 {
	at := y * p.stride + x * 4
	return {p.data[at], p.data[at + 1], p.data[at + 2], p.data[at + 3]}
}

// Targets of one kind: 1 is a topic row and 2 a task line.
targets :: proc(sh: ^appshell.Shell, kind: u64) -> int {
	n := 0
	for c in ui.window_commands(&sh.scene) {
		if c.kind == .Target && u64(c.id) >> 56 == kind {n += 1}
	}
	return n
}

// Pixels of the bar below the lists (points x 200 to 1380, y 785 to 839) that
// differ from its first one by more than 1 in a channel.
bar_ink :: proc(p: ^paint.Pixels, scale: int) -> int {
	first := pixel(p, 210 * scale, 786 * scale)
	n := 0
	for y in 785 * scale ..< 840 * scale {
		for x in 200 * scale ..< 1380 * scale {
			got := pixel(p, x, y)
			for c, i in got {
				if abs(int(c) - int(first[i])) > 1 {
					n += 1
					break
				}
			}
		}
	}
	return n
}

shot :: proc(sh: ^appshell.Shell, scale: int, name: string) -> bool {
	p, err := appshell.shell_capture(sh, 1380, 840, f64(scale))
	if err != .None {
		fmt.eprintfln("driver: capture failed: %v", err)
		return false
	}
	defer paint.release(&p)
	fmt.println(
		`{"shot":"`, name, `","scale":`, scale, `,"width":`, p.width, `,"height":`, p.height,
		`,"sidebar":`, pixel(&p, 10 * scale, 400 * scale),
		`,"canvas":`, pixel(&p, 210 * scale, 5 * scale),
		`,"bar_ink":`, bar_ink(&p, scale),
		`,"topic_targets":`, targets(sh, 1),
		`,"task_targets":`, targets(sh, 2),
		`,"commands":`, len(ui.window_commands(&sh.scene)),
		`,"labels":`, sh.frame.label_count,
		`}`, sep = "",
	)
	return true
}

pixels :: proc() -> int {
	screens := [?]appshell.Screen{topics_screen.SCREEN}
	sources := [?]appmodel.Source{topics_screen.SCREEN.source}
	desk := appshell.Desk{pump = nap, config = {title = "Noko", width = 1380, height = 840}}
	// No worker runs, so the source is never opened.
	hub, made := appmodel.hub_create({}, sources[:], context.allocator)
	if !made {return fail("no hub")}
	defer appmodel.hub_destroy(hub)
	sh, created := appshell.shell_create(screens[:], hub, desk, context.allocator)
	if !created {return fail("no shell")}
	defer appshell.shell_destroy(sh)
	feed :: proc(hub: ^appmodel.Hub, sh: ^appshell.Shell, topics, tasks: int) -> bool {
		if !publish(hub, topics, tasks) {return false}
		_ = appshell.shell_turn({phase = .Live}, sh)
		return true
	}
	if !feed(hub, sh, 256, 4096) {return fail("no memory")}
	if !shot(sh, 1, "light") || !shot(sh, 2, "light") {return 1}
	if !feed(hub, sh, 100, 100) {return fail("no memory")}
	if !shot(sh, 1, "hundred") {return 1}
	if !feed(hub, sh, 256, 4096) {return fail("no memory")}
	if !shot(sh, 1, "again") {return 1}
	// The theme toggle at the foot of the sidebar.
	appshell.shell_pointer(sh, {kind = .Down, x = 100, y = 812})
	appshell.shell_pointer(sh, {kind = .Up, x = 100, y = 812})
	if !shot(sh, 1, "dark") {return 1}
	return 0
}

// ---- real stores, hub and supervisor -----------------------------------------

SIDE :: "topic:side"

data_of :: proc(model: ^appmodel.Model) -> (^topics_screen.Data, bool) {
	_ = appmodel.model_take(model)
	return appmodel.model_data(model, "topics", topics_screen.Data)
}

side_row :: proc(data: ^topics_screen.Data) -> (^topics_screen.Topic_Row, bool) {
	for &row in data.topics {
		if row.id == SIDE {return &row, true}
	}
	return nil, false
}

// Takes snapshots until want answers yes. False after WAIT.
wait_until :: proc(model: ^appmodel.Model, want: proc(data: ^topics_screen.Data) -> bool) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		if data, ok := data_of(model); ok && want(data) {return true}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

has_working :: proc(data: ^topics_screen.Data) -> bool {
	row, ok := side_row(data)
	return ok && len(data.working) == 1 && row.open == 1
}

has_ended :: proc(data: ^topics_screen.Data) -> bool {
	return len(data.working) == 0 && len(data.agents) == 1 && delegate.terminal(data.agents[0].state)
}

is_paused :: proc(data: ^topics_screen.Data) -> bool {
	row, ok := side_row(data)
	return ok && row.life == .Paused
}

print_lines :: proc(model: ^appmodel.Model) -> bool {
	data, ok := data_of(model)
	if !ok {return false}
	row, found := side_row(data)
	if !found {return false}
	fmt.println(`{"topic":"`, row.id, `","open":`, row.open, `,"working":`, row.working, `}`, sep = "")
	for line in row.lines {
		switch line.kind {
		case .Header:
			fmt.println(`{"header":"`, topics_screen.group_title(line.group), `","n":`, line.value, `}`, sep = "")
		case .Task:
			fmt.println(`{"task":"`, data.tasks[line.value].title, `"}`, sep = "")
		case .Agent:
			agent := &data.agents[line.value]
			fmt.println(
				`{"agent":"`, delegate.agent_name(agent.agent), `","state":"`, delegate.state_name(agent.state),
				`"}`, sep = "",
			)
		}
	}
	return true
}

wait_outcome :: proc(model: ^appmodel.Model, ticket: u64) -> (appmodel.Outcome, bool) {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appmodel.model_take(model)
		if outcome, ok := appmodel.model_outcome(model); ok && outcome.ticket == ticket {
			return outcome, true
		}
		time.sleep(10 * time.Millisecond)
	}
	return {}, false
}

act :: proc(hub: ^appmodel.Hub, model: ^appmodel.Model, verb: u8, key: u64) -> (u8, bool) {
	ticket, posted := appmodel.hub_post(hub, 0, verb, key)
	if !posted {return 0, false}
	outcome, done := wait_outcome(model, ticket)
	return outcome.code, done
}

// check.py made the topic, two board tasks and a held agent.
follow :: proc(hub: ^appmodel.Hub, model: ^appmodel.Model) -> int {
	if !wait_until(model, has_working) {
		_ = print_lines(model)
		return fail("the working agent was not shown")
	}
	if !print_lines(model) {return fail("no lines")}
	data, _ := data_of(model)
	cancel_key := data.agents[data.working[0]].key
	code, done := act(hub, model, topics_screen.VERB_CANCEL, cancel_key)
	if !done {return fail("no outcome of the cancel")}
	fmt.println(`{"code":`, code, `}`, sep = "")
	if !wait_until(model, has_ended) {
		_ = print_lines(model)
		return fail("the agent did not end")
	}
	if !print_lines(model) {return fail("no lines")}
	current, _ := data_of(model)
	row, found := side_row(current)
	if !found {return fail("no topic")}
	code, done = act(hub, model, topics_screen.VERB_PAUSE, row.key)
	if !done {return fail("no outcome of the pause")}
	fmt.println(`{"code":`, code, `}`, sep = "")
	if !wait_until(model, is_paused) {return fail("the topic was not shown paused")}
	fmt.println(`{"paused":true}`)
	return 0
}

// Runs a real hub with the production store and hands the model to body.
with_hub :: proc(home: string, body: proc(hub: ^appmodel.Hub, model: ^appmodel.Model) -> int) -> int {
	supervisor, opened := appservice.open(posix.FD(-1), appservice.DEFAULT_TIMING, context.allocator)
	if !opened {return fail("no supervisor")}
	sources := [?]appmodel.Source{topics_screen.SCREEN.source}
	hub, made := appmodel.hub_create({home = home}, sources[:], context.allocator)
	if !made {return fail("no hub")}
	if appservice.spawn(supervisor, appmodel.hub_service(hub)) != .None {return fail("no worker")}
	appmodel.hub_set_visible(hub, true)
	model := appmodel.Model{hub = hub}
	code := body(hub, &model)
	// The process ends here: a worker that did not stop keeps the hub.
	if !appservice.shutdown(supervisor, 10_000) {return fail("the worker did not stop")}
	appmodel.model_destroy(&model)
	appmodel.hub_destroy(hub)
	return code
}

topics :: proc(home: string) -> int {
	return with_hub(home, follow)
}

empty :: proc(home: string) -> int {
	return with_hub(home, proc(hub: ^appmodel.Hub, model: ^appmodel.Model) -> int {
		if !wait_until(model, proc(data: ^topics_screen.Data) -> bool {return true}) {
			return fail("nothing was published")
		}
		data, ok := data_of(model)
		if !ok {return fail("no data")}
		problems := 0
		for problem in data.problems {
			if problem != "" {problems += 1}
		}
		fmt.println(`{"topics":`, len(data.topics), `,"agents":`, len(data.agents), `,"problems":`, problems, `}`, sep = "")
		return 0
	})
}
