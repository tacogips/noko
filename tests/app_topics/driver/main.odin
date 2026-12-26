#+build darwin
// Driver of tests/app_topics/check.py. Every mode prints one JSON object per
// line and judges nothing: the expected values are in check.py. No window is
// ever shown, no menu is opened and HOME must be a private folder directly in
// the given scratch folder.
//
// usage: driver pixels|topics|empty|records|session SCRATCH
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import topics_screen "../../../odin/appscreens/topics"
import appshell "../../../odin/appshell"
import delegate "../../../odin/delegate"
import tp "../../../odin/topics"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import kit "../../app_shell/kit"

WAIT :: 30 * time.Second
// The live session: the periods of a visible window.
LIVE :: kit.Config{grace_ms = 10_000, visible = true}

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return fail("usage: driver pixels|topics|empty|records|session SCRATCH")}
	home := string(posix.getenv("HOME"))
	if why := kit.check_home(home, args[1], context.temp_allocator); why != .None {
		fmt.eprintfln("driver: HOME refused: %v", why)
		return 1
	}
	switch args[0] {
	case "pixels": return pixels()
	case "topics": return topics(home)
	case "empty": return empty(home)
	case "records": return records()
	case "session": return kit.session_control({LIVE}, home, args[1])
	}
	return fail("unknown mode")
}

// ---- pixels ------------------------------------------------------------------

nap :: proc(user: rawptr, wait_ms: int) -> bool {
	time.sleep(time.Millisecond)
	return true
}

// Refuses the request for a name with index `at`, once, and grants every other
// one. asked counts them all.
Denial :: struct {
	backing:   mem.Allocator, // lifetime: the draft's, set by publish
	at, asked: int,
}

// lifetime: d outlives the returned allocator.
denying :: proc(d: ^Denial) -> mem.Allocator {
	return {procedure = denying_proc, data = d}
}

denying_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	d := (^Denial)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		d.asked += 1
		if d.asked - 1 == d.at {return nil, .Out_Of_Memory}
	}
	return d.backing.procedure(d.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

// The id of topic number, formatted here and copied into a: whole or none.
topic_label :: proc(a: mem.Allocator, number: int) -> (string, bool) {
	text: [32]u8
	out, err := strings.clone(fmt.bprintf(text[:], "topic:t%d", number), a)
	return out, err == nil
}

// Publishes topics topics and tasks board tasks, all of the first topic and all
// in one lane. A draft that lacks anything is given up and nothing is
// published. denial refuses one of its names, for a control.
publish :: proc(hub: ^appmodel.Hub, topics, tasks: int, denial: ^Denial = nil) -> (published: bool) {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	whole := false
	// safety: publish owns the draft until hub_publish takes it.
	defer if !whole {appmodel.snapshot_free(snapshot, hub.allocator)}
	a := draft.allocator
	names := a
	if denial != nil {
		denial.backing = a
		names = denying(denial)
	}
	data, made := appmodel.draft_new(&draft, topics_screen.Data)
	stored, serr := make([]topics_screen.Topic_In, topics, a)
	board, berr := make([]topics_screen.Task_In, tasks, a)
	if !made || serr != nil || berr != nil {return false}
	for &t, i in stored {
		id := topic_label(names, i) or_return
		t = {id = id, life = .Active}
	}
	for &t, i in board {
		t = {id = u64(i + 1), topic = "topic:t0", title = "task", kind = .Task, status = .Todo}
	}
	if !topics_screen.assemble(data, stored, board, nil, false, a, a) {return false}
	// Every part is given here, as after a first read of all three.
	data.known = {.Topics, .Board, .Agents}
	whole = true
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

Shot :: struct {
	shot:                                                     string,
	scale, width, height:                                     int,
	sidebar, canvas:                                          [4]u8,
	bar_ink, topic_targets, task_targets, commands, labels: int,
	held_topics, held_tasks:                                  int, // in the model the capture drew
}

shot :: proc(sh: ^appshell.Shell, scale: int, name: string) -> bool {
	p, err := appshell.shell_capture(sh, 1380, 840, f64(scale))
	if err != .None {
		fmt.eprintfln("driver: capture failed: %v", err)
		return false
	}
	defer paint.release(&p)
	// Only the lengths are read, and nothing newer is taken.
	data, held := appmodel.model_data(&sh.model, topics_screen.SCREEN.source.id, topics_screen.Data)
	if !held {
		fmt.eprintln("driver: the capture holds no topics")
		return false
	}
	return kit.emit(Shot{
		shot = name, scale = scale, width = p.width, height = p.height,
		sidebar = pixel(&p, 10 * scale, 400 * scale), canvas = pixel(&p, 210 * scale, 5 * scale),
		bar_ink = bar_ink(&p, scale), topic_targets = targets(sh, 1), task_targets = targets(sh, 2),
		commands = len(ui.window_commands(&sh.scene)), labels = sh.frame.label_count,
		held_topics = len(data.topics), held_tasks = len(data.tasks),
	}, context.temp_allocator)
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

side_row :: proc(data: ^topics_screen.Data) -> (^topics_screen.Topic_Row, bool) {
	for &row in data.topics {
		if row.id == SIDE {return &row, true}
	}
	return nil, false
}

// True when the agent is of the side topic.
on_side :: proc(data: ^topics_screen.Data, agent: ^topics_screen.Agent_Row) -> bool {
	return agent.topic >= 0 && int(agent.topic) < len(data.topics) && data.topics[agent.topic].id == SIDE
}

// The key of the one working agent, which is of the side topic and can be
// cancelled.
working_agent :: proc(data: ^topics_screen.Data) -> (key: u64, ok: bool) {
	if len(data.working) != 1 {return}
	at := int(data.working[0])
	if at < 0 || at >= len(data.agents) {return}
	agent := &data.agents[at]
	if !on_side(data, agent) || !topics_screen.can_cancel(agent) {return}
	return agent.key, true
}

// Whether a snapshot is the one waited for. key: of the cancelled agent, or 0.
Want :: proc(data: ^topics_screen.Data, key: u64) -> bool

has_working :: proc(data: ^topics_screen.Data, key: u64) -> bool {
	row, ok := side_row(data)
	if !ok || row.open != 1 {return false}
	_, found := working_agent(data)
	return found
}

// The one agent is the cancelled one and has ended, and its topic can be paused.
has_ended :: proc(data: ^topics_screen.Data, key: u64) -> bool {
	if len(data.working) != 0 || len(data.agents) != 1 {return false}
	agent := &data.agents[0]
	if agent.key != key || !delegate.terminal(agent.state) || !on_side(data, agent) {return false}
	row, ok := side_row(data)
	return ok && row.listed && row.key != 0
}

is_paused :: proc(data: ^topics_screen.Data, key: u64) -> bool {
	row, ok := side_row(data)
	return ok && row.life == .Paused
}

any_data :: proc(data: ^topics_screen.Data, key: u64) -> bool {
	return true
}

// What the steps of follow read and ask.
View :: struct {
	ctx:  rawptr, // lifetime: owned by the caller of follow_topics
	// The newest snapshot, borrowed until the next call of take or act; nil when
	// there is none yet. more false: there will be no other one.
	take: proc(ctx: rawptr) -> (data: ^topics_screen.Data, more: bool),
	// Posts the request and waits for its outcome.
	act:  proc(ctx: rawptr, verb: u8, key: u64) -> (code: u8, ok: bool),
}

// The first snapshot that want accepts. ok false: data is what the last take
// returned, nil when that was none. Every earlier one has expired.
next_where :: proc(view: View, want: Want, key: u64) -> (data: ^topics_screen.Data, ok: bool) {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		got, more := view.take(view.ctx)
		data = got
		if got != nil && want(got, key) {return got, true}
		if !more {break}
		time.sleep(10 * time.Millisecond)
	}
	return data, false
}

Topic_Line :: struct {
	topic:         string,
	open, working: int,
}

Header_Line :: struct {
	header: string,
	n:      i32,
}

Task_Line :: struct {
	task: string,
}

Agent_Line :: struct {
	agent, state: string,
}

// The side topic and its lines. False at the first line that was not written.
print_lines :: proc(data: ^topics_screen.Data, memory: kit.Memory) -> bool {
	row, found := side_row(data)
	if !found {return false}
	if !kit.emit_step(Topic_Line{row.id, row.open, row.working}, memory) {return false}
	for line in row.lines {
		at := int(line.value)
		written := false
		switch line.kind {
		case .Header:
			written = kit.emit_step(Header_Line{topics_screen.group_title(line.group), line.value}, memory)
		case .Task:
			if at >= 0 && at < len(data.tasks) {written = kit.emit_step(Task_Line{data.tasks[at].title}, memory)}
		case .Agent:
			if at >= 0 && at < len(data.agents) {
				agent := &data.agents[at]
				written = kit.emit_step(Agent_Line{delegate.agent_name(agent.agent), delegate.state_name(agent.state)}, memory)
			}
		}
		if !written {return false}
	}
	return true
}

Code_Line :: struct {
	code: u8,
}

Paused_Line :: struct {
	paused: bool,
}

// Cancel the working agent of the side topic, then pause that topic once that
// very agent has ended. Each request follows the lines of the one snapshot its
// key was taken from. check.py made the topic, two board tasks and a held agent.
follow_topics :: proc(view: View, memory: kit.Memory) -> int {
	data, ok := next_where(view, has_working, 0)
	if !ok {
		if data != nil {_ = print_lines(data, memory)}
		return fail("the working agent was not shown")
	}
	// Only scalars live past the next take or act.
	agent_key, found := working_agent(data)
	if !found || !print_lines(data, memory) {return 1}
	code, done := view.act(view.ctx, topics_screen.VERB_CANCEL, agent_key)
	if !done {return fail("no outcome of the cancel")}
	if !kit.emit_step(Code_Line{code}, memory) {return 1}
	data, ok = next_where(view, has_ended, agent_key)
	if !ok {
		if data != nil {_ = print_lines(data, memory)}
		return fail("the agent did not end")
	}
	row, listed := side_row(data)
	if !listed {return fail("no topic")}
	topic_key := row.key
	if !print_lines(data, memory) {return 1}
	code, done = view.act(view.ctx, topics_screen.VERB_PAUSE, topic_key)
	if !done {return fail("no outcome of the pause")}
	if !kit.emit_step(Code_Line{code}, memory) {return 1}
	if _, paused := next_where(view, is_paused, 0); !paused {return fail("the topic was not shown paused")}
	return 0 if kit.emit_step(Paused_Line{true}, memory) else 1
}

live_take :: proc(ctx: rawptr) -> (data: ^topics_screen.Data, more: bool) {
	s := (^kit.Session)(ctx)
	_ = appmodel.model_take(&s.model)
	got, ok := appmodel.model_data(&s.model, "topics", topics_screen.Data)
	return got if ok else nil, true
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

live_act :: proc(ctx: rawptr, verb: u8, key: u64) -> (code: u8, ok: bool) {
	s := (^kit.Session)(ctx)
	ticket := appmodel.hub_post(s.hub, 0, verb, key) or_return
	outcome := wait_outcome(&s.model, ticket) or_return
	return outcome.code, true
}

follow :: proc(s: ^kit.Session, user: rawptr) -> int {
	return follow_topics({ctx = s, take = live_take, act = live_act}, kit.live_memory())
}

// Runs a real hub with the production store and hands the session to body.
with_hub :: proc(home: string, body: proc(s: ^kit.Session, user: rawptr) -> int) -> int {
	sources := [?]appmodel.Source{topics_screen.SCREEN.source}
	code, _ := kit.session_run(kit.production(), LIVE, {home = home}, sources[:], body, nil)
	return code
}

topics :: proc(home: string) -> int {
	return with_hub(home, follow)
}

Empty_Line :: struct {
	topics, agents, problems: int,
}

empty :: proc(home: string) -> int {
	return with_hub(home, proc(s: ^kit.Session, user: rawptr) -> int {
		data, ok := next_where({ctx = s, take = live_take}, any_data, 0)
		if !ok {return fail("nothing was published")}
		problems := 0
		for problem in data.problems {
			if problem != "" {problems += 1}
		}
		return 0 if kit.emit(Empty_Line{len(data.topics), len(data.agents), problems}, context.temp_allocator) else 1
	})
}

// ---- the steps of follow under replaced snapshots and refused output ---------

// Snapshots handed out in order, one for each take, and the requests noted. A
// nil entry is a take with none; more is false with the last entry.
Control :: struct {
	shots:  []^topics_screen.Data, // lifetime: owned by the caller of traced
	at:     int,
	memory: kit.Memory,
	steps:  ^kit.Steps, // lifetime: owned by the caller of traced
}

queued_take :: proc(ctx: rawptr) -> (data: ^topics_screen.Data, more: bool) {
	c := (^Control)(ctx)
	if c.at >= len(c.shots) {return nil, false}
	data = c.shots[c.at]
	c.at += 1
	return data, c.at < len(c.shots)
}

// The cancel answers Requested and the pause Done.
noted_act :: proc(ctx: rawptr, verb: u8, key: u64) -> (code: u8, ok: bool) {
	cancel := verb == topics_screen.VERB_CANCEL
	kit.note_request((^Control)(ctx).steps, "cancel" if cancel else "pause", key)
	return u8(topics_screen.Act_Code.Requested if cancel else topics_screen.Act_Code.Done), true
}

follow_control :: proc(s: ^kit.Session, user: rawptr) -> int {
	c := (^Control)(user)
	return follow_topics({ctx = c, take = queued_take, act = noted_act}, c.memory)
}

// The storage of one synthetic snapshot: the side topic, another one, one board
// task and one agent.
Synthetic :: struct {
	data:    topics_screen.Data,
	topics:  [2]topics_screen.Topic_Row,
	tasks:   [1]topics_screen.Task_Row,
	agents:  [1]topics_screen.Agent_Row,
	working: [1]i32,
	lines:   [4]topics_screen.Line,
}

// lifetime: s owns everything that the returned data points at.
synthetic :: proc(s: ^Synthetic, key: u64, state: delegate.State, life: tp.Lifecycle) -> ^topics_screen.Data {
	busy := !delegate.terminal(state)
	s.tasks[0] = {id = 1, title = "Write \"the\" guide", kind = .Task, status = .Todo}
	s.agents[0] = {id = "d1", key = key, topic = 0, agent = .Claude_Code, state = state}
	if busy {
		s.lines = {
			{kind = .Header, group = .Working, value = 1},
			{kind = .Agent, group = .Working, value = 0},
			{kind = .Header, group = .Todo, value = 1},
			{kind = .Task, group = .Todo, value = 0},
		}
	} else {
		s.lines = {
			{kind = .Header, group = .Todo, value = 1},
			{kind = .Task, group = .Todo, value = 0},
			{kind = .Header, group = .Finished, value = 1},
			{kind = .Agent, group = .Finished, value = 0},
		}
	}
	s.topics[0] = {id = SIDE, key = 5, listed = true, life = life, open = 1, working = 1 if busy else 0, lines = s.lines[:]}
	s.topics[1] = {id = "topic:other", key = 6, listed = true}
	s.data = {topics = s.topics[:], tasks = s.tasks[:], agents = s.agents[:], working = s.working[:1 if busy else 0]}
	return &s.data
}

Dropped_Line :: struct {
	family:    string,
	published: bool,
}

Labels_Line :: struct {
	topics:     int,
	last_topic: string,
}

// The name of the last topic, far off the screen, refused: the model takes
// nothing. Then the whole list, with its last name.
names_are_whole_or_nothing :: proc() -> bool {
	sources := [?]appmodel.Source{topics_screen.SCREEN.source}
	hub, made := appmodel.hub_create({}, sources[:], context.allocator)
	if !made {return false}
	defer appmodel.hub_destroy(hub)
	model := appmodel.Model{hub = hub}
	defer appmodel.model_destroy(&model)
	denial := Denial{at = 255}
	published := publish(hub, 256, 4096, &denial)
	line := Dropped_Line{"topic", published || appmodel.model_take(&model) != {}}
	if !kit.emit(line, context.temp_allocator) {return false}
	if !publish(hub, 256, 4096) || appmodel.model_take(&model) != {0} {return false}
	data, ok := appmodel.model_data(&model, "topics", topics_screen.Data)
	if !ok || len(data.topics) == 0 {return false}
	return kit.emit(Labels_Line{len(data.topics), data.topics[len(data.topics) - 1].id}, context.temp_allocator)
}

// Replaced and foreign snapshots, then each place of the output that can fail.
// check.py holds what each must have done.
records :: proc() -> int {
	if !names_are_whole_or_nothing() {return 1}
	stored: [7]Synthetic
	working := synthetic(&stored[0], 9, .Running, .Active)
	ended := synthetic(&stored[1], 9, .Cancelled, .Active)
	paused := synthetic(&stored[2], 9, .Cancelled, .Paused)
	another_ended := synthetic(&stored[3], 10, .Cancelled, .Active)
	elsewhere := synthetic(&stored[4], 9, .Running, .Active)
	stored[4].agents[0].topic = 1
	past_end := synthetic(&stored[5], 9, .Running, .Active)
	stored[5].working[0] = 7
	cancelling := synthetic(&stored[6], 9, .Running, .Active)
	stored[6].agents[0].cancelling = true
	nothing: topics_screen.Data

	normal := [?]^topics_screen.Data{working, ended, paused}
	emptied := [?]^topics_screen.Data{working, &nothing, ended, paused}
	replaced := [?]^topics_screen.Data{working, another_ended}
	replaced_then_none := [?]^topics_screen.Data{working, another_ended, nil}
	outside := [?]^topics_screen.Data{elsewhere}
	outside_then_none := [?]^topics_screen.Data{elsewhere, nil}
	beyond := [?]^topics_screen.Data{past_end}
	taken := [?]^topics_screen.Data{cancelling}
	none := [?]^topics_screen.Data{&nothing}
	// whole: the lines written before the faulted one. A transcript has 5 lines,
	// the code, 5 lines, the code and the last record.
	cases := [?]struct {
		name:          string,
		shots:         []^topics_screen.Data,
		whole, prefix: int,
		step:          int,
	}{
		{"emptied between takes", emptied[:], kit.ALL, 0, max(int)},
		{"another agent ended", replaced[:], kit.ALL, 0, max(int)},
		{"another agent ended, then none", replaced_then_none[:], kit.ALL, 0, max(int)},
		{"working on another topic", outside[:], kit.ALL, 0, max(int)},
		{"on another topic, then none", outside_then_none[:], kit.ALL, 0, max(int)},
		{"working index past the end", beyond[:], kit.ALL, 0, max(int)},
		{"already cancelling", taken[:], kit.ALL, 0, max(int)},
		{"nothing", none[:], kit.ALL, 0, max(int)},
		{"first line cut", normal[:], 0, 5, max(int)},
		{"line before cancel unended", normal[:], 4, kit.ALL, max(int)},
		{"code unended", normal[:], 5, kit.ALL, max(int)},
		{"line before pause cut", normal[:], 10, 5, max(int)},
		{"last record unended", normal[:], 12, kit.ALL, max(int)},
		{"short writes", normal[:], kit.ALL, 0, 3},
	}
	for c in cases {
		writer := kit.Faulty{whole = c.whole, prefix = c.prefix, step = c.step}
		noted: kit.Steps
		control := Control{shots = c.shots, memory = kit.live_memory(), steps = &noted}
		control.memory.out = kit.faulty(&writer)
		if !kit.traced(c.name, LIVE, follow_control, &control, &noted) {return 1}
	}
	return 0
}
