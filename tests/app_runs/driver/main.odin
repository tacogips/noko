#+build darwin
// Driver of tests/app_runs/check.py. Every mode prints one JSON object per line
// and judges nothing: the expected values are in check.py. No window is ever
// shown and HOME must be a private folder directly in the given scratch folder.
//
// usage: driver pixels|runs|damaged|log|records|session|instance SCRATCH
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import operations_screen "../../../odin/appscreens/operations"
import runs_screen "../../../odin/appscreens/runs"
import timeline_screen "../../../odin/appscreens/timeline"
import runtrace "../../../odin/appscreens/timeline/trace"
import appshell "../../../odin/appshell"
import runhost "../../../odin/runhost"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../../app_shell/kit"

WAIT :: 30 * time.Second
// The live session: the periods of a hidden window.
LIVE :: kit.Config{grace_ms = 10_000, visible = false}

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return fail("usage: driver pixels|runs|damaged|log|records|session|instance SCRATCH")}
	home := string(posix.getenv("HOME"))
	if why := kit.check_home(home, args[1], context.temp_allocator); why != .None {
		fmt.eprintfln("driver: HOME refused: %v", why)
		return 1
	}
	switch args[0] {
	case "pixels": return pixels()
	case "runs": return runs(home)
	case "instance": return instance_timeline(home, args[1])
	case "damaged": return damaged(home)
	case "log": return service_log(home)
	case "records": return records()
	case "session": return kit.session_control({LIVE}, home, args[1])
	}
	return fail("unknown mode")
}

// ---- pixels ------------------------------------------------------------------

Shot :: struct {
	shot:                                string,
	scale, width, height:                int,
	row1, row2, row1_far, row2_far:      [4]int,
	run_rows, event_rows, commands, labels: int,
	held_events:                         int, // in the model the capture drew
}

nap :: proc(user: rawptr, wait_ms: int) -> bool {
	time.sleep(time.Millisecond)
	return true
}

// Channel order is BGRA.
pixel :: proc(p: ^paint.Pixels, x, y: int) -> [4]int {
	at := y * p.stride + x * 4
	return {int(p.data[at]), int(p.data[at + 1]), int(p.data[at + 2]), int(p.data[at + 3])}
}

publish_runs :: proc(hub: ^appmodel.Hub, count: int) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	data, made := appmodel.draft_new(&draft, runs_screen.Data)
	rows, err := make([]runs_screen.Row, count, draft.allocator)
	if !made || err != nil {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	for &row, i in rows {
		row.number, row.state, row.version = u64(count - i), .Completed, 1
		row.workflow_n = copy(row.workflow[:], "daily")
	}
	data^ = {rows = rows, total = count}
	appmodel.hub_publish(hub, 0, snapshot, draft)
	return true
}

// Run 30 with two steps of 5 seconds each and count events.
publish_timeline :: proc(hub: ^appmodel.Hub, count: int) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	data, made := appmodel.draft_new(&draft, timeline_screen.Data)
	attempts, aerr := make([]timeline_screen.Step_Row, 2, draft.allocator)
	events, eerr := make([]timeline_screen.Event_Line, count, draft.allocator)
	if !made || aerr != nil || eerr != nil {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	for &row, i in attempts {
		row.entry = runtrace.Attempt {
			ticket   = {run_id = 30, serial = u32(i + 1), step = u32(i)},
			attempt  = u64(i + 1),
			started  = u64(i) * 5000,
			ended    = u64(i + 1) * 5000,
			launched = true,
			closed   = true,
			phase    = .Done,
		}
		row.ordinal = 1
	}
	for &line, i in events {
		line.row = {revision = u64(i + 2), kind = .Reserve}
	}
	data^ = {run = 30, recorded = true, ending = .Succeeded, now = 10000, attempts = attempts, step_count = 2, events = events}
	appmodel.hub_publish(hub, 1, snapshot, draft)
	return true
}

shot :: proc(sh: ^appshell.Shell, scale: int, name: string) -> bool {
	p, err := appshell.shell_capture(sh, 1380, 840, f64(scale))
	if err != .None {
		fmt.eprintfln("driver: capture failed: %v", err)
		return false
	}
	defer paint.release(&p)
	// Only its length is read, and nothing newer is taken.
	data, held := appmodel.model_data(&sh.model, timeline_screen.SCREEN.source.id, timeline_screen.Data)
	if !held {
		fmt.eprintln("driver: the capture holds no timeline")
		return false
	}
	out := Shot{shot = name, scale = scale, width = p.width, height = p.height, held_events = len(data.events)}
	out.row1 = pixel(&p, 1007 * scale, 114 * scale)
	out.row2 = pixel(&p, 1007 * scale, 142 * scale)
	out.row1_far = pixel(&p, 1245 * scale, 114 * scale)
	out.row2_far = pixel(&p, 1245 * scale, 142 * scale)
	commands := ui.window_commands(&sh.scene)
	for c in commands {
		// KIND_RUN of the Timeline screen is 1.
		if c.kind == .Target && u64(c.id) >> 56 == 1 {out.run_rows += 1}
	}
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.text == "reserve" {out.event_rows += 1}
	}
	out.commands, out.labels = len(commands), sh.frame.label_count
	return kit.emit(out, context.temp_allocator)
}

pixels :: proc() -> int {
	screens := [?]appshell.Screen{runs_screen.SCREEN, timeline_screen.SCREEN}
	sources := [?]appmodel.Source{runs_screen.SCREEN.source, timeline_screen.SCREEN.source}
	// The sources are never opened: no worker runs in this mode.
	hub, made := appmodel.hub_create({}, sources[:], context.allocator)
	if !made {return fail("no hub")}
	defer appmodel.hub_destroy(hub)
	desk := appshell.Desk{pump = nap, config = {title = "Noko", width = 1380, height = 840}}
	sh, created := appshell.shell_create(screens[:], hub, desk, context.allocator)
	if !created {return fail("no shell")}
	defer appshell.shell_destroy(sh)
	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
	if !publish_runs(hub, 30) || !publish_timeline(hub, 40) {return fail("no memory")}
	_ = appshell.shell_turn({phase = .Live}, sh)
	// The first frame selects the newest run; the second one shows it.
	warm, err := appshell.shell_capture(sh, 1380, 840, 1)
	if err != .None {return fail("capture failed")}
	paint.release(&warm)
	if !shot(sh, 1, "steps") || !shot(sh, 2, "steps") {return 1}
	// The Events tab.
	appshell.shell_pointer(sh, {kind = .Down, x = 600, y = 82})
	appshell.shell_pointer(sh, {kind = .Up, x = 600, y = 82})
	if !shot(sh, 1, "events40") {return 1}
	if !publish_timeline(hub, 4095) {return fail("no memory")}
	_ = appshell.shell_turn({phase = .Live}, sh)
	if !shot(sh, 1, "events4095") {return 1}
	return 0
}

// ---- real store, hub and supervisor ------------------------------------------

RUNS :: 0
TIMELINE :: 1
OPERATIONS :: 2

timeline_data :: proc(app: ^kit.Session) -> (^timeline_screen.Data, bool) {
	_ = appmodel.model_take(&app.model)
	return appmodel.model_data(&app.model, "timeline", timeline_screen.Data)
}

wait_first :: proc(app: ^kit.Session) -> (run: u64, ok: bool) {
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		if data, has := timeline_data(app); has {return data.run, true}
		time.sleep(10 * time.Millisecond)
	}
	return 0, false
}

// Posts the key and waits for its outcome.
post :: proc(app: ^kit.Session, run, attempt: u64) -> (code: int, ok: bool) {
	key, good := timeline_screen.show_key(run, attempt)
	if !good {return}
	ticket, posted := appmodel.hub_post(app.hub, TIMELINE, timeline_screen.VERB_SHOW, key)
	if !posted {return}
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		_ = appmodel.model_take(&app.model)
		if outcome, has := appmodel.model_outcome(&app.model); has && outcome.ticket == ticket {
			return int(outcome.code), true
		}
		time.sleep(10 * time.Millisecond)
	}
	return
}

Run_Line :: struct {
	run:    u64,
	code:   int,
	names:  []string,
	phases: []string,
	events: []string,
	open:   bool,
}

Output_Line :: struct {
	run, attempt: u64,
	code:         int,
	output:       string,
	lines:        []string,
}

// The line of a followed run, made of the published fields. Its lists are of a;
// names and texts are borrowed from data until the next model_take. False:
// memory was refused and there is no line.
run_line :: proc(data: ^timeline_screen.Data, code: int, a: mem.Allocator) -> (Run_Line, bool) {
	phases, perr := make([]string, len(data.attempts), a)
	events, eerr := make([]string, len(data.events), a)
	if perr != nil || eerr != nil {return {}, false}
	for row, i in data.attempts {phases[i] = reflect.enum_string(row.phase)}
	for line, i in data.events {
		names := runhost.event_row_names(line.row)
		text, err := strings.concatenate({names.kind, "|", names.outcome, "|", names.cause}, a)
		if err != nil {return {}, false}
		events[i] = text
	}
	return {run = data.run, code = code, names = data.steps, phases = phases, events = events, open = data.open}, true
}

// Asks for the run and attempt and waits for the data that answers, borrowed
// until the next request. open: a run that is still open answers for itself.
Ask :: proc(ctx: rawptr, run, attempt: u64, open: bool) -> (data: ^timeline_screen.Data, code: int, ok: bool)

// ctx: the ^kit.Session.
ask_hub :: proc(ctx: rawptr, run, attempt: u64, open: bool) -> (data: ^timeline_screen.Data, code: int, ok: bool) {
	app := (^kit.Session)(ctx)
	answered, posted := post(app, run, attempt)
	if !posted {return}
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		got, has := timeline_data(app)
		if has && got.run == run && got.attempt == attempt &&
		   (attempt != 0 || got.recorded && (got.open if open else got.ending != .None)) {
			return got, answered, true
		}
		time.sleep(10 * time.Millisecond)
	}
	return
}

// Nothing more is asked for unless the line of the answer was written.
show_run :: proc(ask: Ask, ctx: rawptr, memory: kit.Memory, run: u64, open: bool) -> bool {
	data, code, ok := ask(ctx, run, 0, open)
	if !ok {return false}
	line, made := run_line(data, code, memory.build)
	return made && kit.emit_step(line, memory)
}

show_output :: proc(ask: Ask, ctx: rawptr, memory: kit.Memory, run, attempt: u64) -> bool {
	data, code, ok := ask(ctx, run, attempt, false)
	if !ok {return false}
	line := Output_Line{run = data.run, attempt = data.attempt, code = code, output = reflect.enum_string(data.output), lines = data.lines}
	return kit.emit_step(line, memory)
}

// Runs 1 and 2 have ended and run 3 is held by its agent; check.py made them.
follow_runs :: proc(ask: Ask, ctx: rawptr, memory: kit.Memory) -> int {
	if !show_run(ask, ctx, memory, 1, false) || !show_output(ask, ctx, memory, 1, 1) {return fail("run 1 was not shown")}
	if !show_run(ask, ctx, memory, 2, false) || !show_output(ask, ctx, memory, 2, 1) || !show_output(ask, ctx, memory, 2, 2) {
		return fail("run 2 was not shown")
	}
	if !show_run(ask, ctx, memory, 3, true) || !show_output(ask, ctx, memory, 3, 2) {return fail("run 3 was not shown")}
	return 0
}

// user: the u64 that gets the run of the first snapshot.
first_snapshot :: proc(app: ^kit.Session, user: rawptr) -> bool {
	run, ok := wait_first(app)
	(^u64)(user)^ = run
	return ok
}

First_Line :: struct {
	first: u64,
}

follow :: proc(app: ^kit.Session, user: rawptr) -> int {
	if !kit.emit(First_Line{(^u64)(user)^}, context.temp_allocator) {return 1}
	return follow_runs(ask_hub, app, kit.live_memory())
}

// The live session of this screen; the sources keep their order, which RUNS,
// TIMELINE and OPERATIONS name.
session :: proc(home: string, body: proc(app: ^kit.Session, user: rawptr) -> int, user: rawptr) -> int {
	sources := [?]appmodel.Source{runs_screen.SCREEN.source, timeline_screen.SCREEN.source, operations_screen.SCREEN.source}
	code, _ := kit.session_run(kit.production(), LIVE, {home = home}, sources[:], body, user)
	return code
}

runs :: proc(home: string) -> int {
	body :: proc(app: ^kit.Session, user: rawptr) -> int {return kit.after_first(app, user, first_snapshot, follow)}
	first: u64
	return session(home, body, &first)
}

Damaged_Line :: struct {
	code:    int,
	data:    bool,
	output:  string,
	lines:   int,
	problem: string,
}

// The problem text of a failed source, copied into a.
problem_copy :: proc(health: ^appmodel.Health, a: mem.Allocator) -> (string, bool) {
	text, err := strings.clone(appmodel.problem_text(&health.problem), a)
	return text, err == nil
}

// The line of what a damaged copy answered: its data, or the problem text copied
// into memory. data is nil when none answered.
report_damaged :: proc(data: ^timeline_screen.Data, health: ^appmodel.Health, code: int, memory: kit.Memory) -> bool {
	out := Damaged_Line{code = code}
	if data != nil {
		out.data, out.output, out.lines = true, reflect.enum_string(data.output), len(data.lines)
	} else if health.failed {
		problem, copied := problem_copy(health, memory.build)
		if !copied {
			fmt.eprintln("driver: no memory")
			return false
		}
		out.problem = problem
	}
	return kit.emit_step(out, memory)
}

// Attempt 2 of run 2 in a damaged copy.
read_damaged :: proc(app: ^kit.Session, user: rawptr) -> int {
	code, posted := post(app, 2, 2)
	if !posted {return fail("no answer")}
	answer: ^timeline_screen.Data
	health := &app.model.health[TIMELINE]
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		data, has := timeline_data(app)
		health = &app.model.health[TIMELINE]
		if has && data.run == 2 && data.attempt == 2 {
			answer = data
			break
		}
		if health.failed {break}
		time.sleep(10 * time.Millisecond)
	}
	return 0 if report_damaged(answer, health, code, kit.live_memory()) else 1
}

damaged :: proc(home: string) -> int {
	body :: proc(app: ^kit.Session, user: rawptr) -> int {return kit.after_first(app, user, first_snapshot, read_damaged)}
	first: u64
	return session(home, body, &first)
}

Log_Line :: struct {
	entries: []string,
	skipped: int,
	absent:  bool,
}

// Like run_line: all of the entries or no line.
log_line :: proc(data: ^operations_screen.Data, a: mem.Allocator) -> (Log_Line, bool) {
	entries, eerr := make([]string, len(data.entries), a)
	if eerr != nil {return {}, false}
	for &e, i in data.entries {
		text, err := strings.concatenate({operations_screen.text_of(&e.name), "|", operations_screen.text_of(&e.event), "|", operations_screen.text_of(&e.detail)}, a)
		if err != nil {return {}, false}
		entries[i] = text
	}
	return {entries = entries, skipped = data.skipped, absent = data.absent}, true
}

report_log :: proc(data: ^operations_screen.Data, memory: kit.Memory) -> bool {
	line, made := log_line(data, memory.build)
	return made && kit.emit_step(line, memory)
}

read_log :: proc(app: ^kit.Session, user: rawptr) -> int {
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		_ = appmodel.model_take(&app.model)
		data, has := appmodel.model_data(&app.model, "operations", operations_screen.Data)
		if has {return 0 if report_log(data, kit.live_memory()) else 1}
		time.sleep(10 * time.Millisecond)
	}
	return fail("no log data")
}

service_log :: proc(home: string) -> int {
	return session(home, read_log, nil)
}

// ---- records under refused memory --------------------------------------------

Refused_Line :: struct {
	builder: string,
	refused: int,
}

Problem_Line :: struct {
	problem: string,
}

// How many requests for memory a builder makes, each refused in turn without a
// record, and then the record itself. check.py holds the expected lines.
refused_line :: proc(builder: string, ctx: rawptr, build: proc(ctx: rawptr, a: mem.Allocator) -> bool) -> bool {
	count, ok := kit.refusals(ctx, build)
	return ok && kit.emit(Refused_Line{builder, count}, context.temp_allocator)
}

set_text :: proc(t: ^operations_screen.Text, value: string) {
	t.n = u8(copy(t.bytes[:], value))
}

records :: proc() -> int {
	a := context.temp_allocator
	steps := [?]string{"a", "q"}
	attempts: [2]timeline_screen.Step_Row
	attempts[0].phase, attempts[1].phase = .Done, .Running
	events: [2]timeline_screen.Event_Line
	events[0].row = {revision = 2, kind = .Reserve}
	events[1].row = {revision = 3, kind = .Dispatch}
	timeline := timeline_screen.Data{run = 7, open = true, steps = steps[:], attempts = attempts[:], events = events[:]}
	if !refused_line("events", &timeline, proc(ctx: rawptr, a: mem.Allocator) -> bool {
		_, ok := run_line((^timeline_screen.Data)(ctx), 0, a)
		return ok
	}) {return 1}
	line, made := run_line(&timeline, 0, a)
	if !made || !kit.emit(line, a) {return 1}

	entries: [2]operations_screen.Entry
	set_text(&entries[0].name, "watch")
	set_text(&entries[0].event, "started")
	set_text(&entries[1].name, "feed")
	set_text(&entries[1].event, "restarted")
	set_text(&entries[1].detail, "exit")
	logs := [?]operations_screen.Data{{entries = entries[:], skipped = 1}, {absent = true}}
	for &data, i in logs {
		if !refused_line("log" if i == 0 else "empty log", &data, proc(ctx: rawptr, a: mem.Allocator) -> bool {
			_, ok := log_line((^operations_screen.Data)(ctx), a)
			return ok
		}) {return 1}
		entry_line, built := log_line(&data, a)
		if !built || !kit.emit(entry_line, a) {return 1}
	}

	health := appmodel.Health{failed = true}
	appmodel.problem_set(&health.problem, "The journal of run 2 is damaged.")
	if !refused_line("problem", &health, proc(ctx: rawptr, a: mem.Allocator) -> bool {
		_, ok := problem_copy((^appmodel.Health)(ctx), a)
		return ok
	}) {return 1}
	problem, copied := problem_copy(&health, a)
	if !copied || !kit.emit(Problem_Line{problem}, a) {return 1}

	// A line that cannot be serialized is not written at all.
	none := kit.Refusing{backing = a}
	written := kit.emit(line, kit.refusing(&none))
	if !kit.emit(Refused_Line{"serialization", 0 if written else 1}, a) {return 1}
	return 0 if refusals_stop_the_steps() else 1
}

// ---- the steps of the live modes under refused memory ------------------------

Control_Mode :: enum u8 {
	Runs,
	Damaged,
	Log,
}

// What one live step runs on in a control. Every pointer is owned by the caller
// of traced.
Control :: struct {
	mode:   Control_Mode,
	memory: kit.Memory,
	steps:  ^kit.Steps,
	answer: ^timeline_screen.Data, // what ask_noted hands out
	health: ^appmodel.Health,
	log:    ^operations_screen.Data,
}

// Notes the request in place of the post and answers it from control.answer.
ask_noted :: proc(ctx: rawptr, run, attempt: u64, open: bool) -> (data: ^timeline_screen.Data, code: int, ok: bool) {
	c := (^Control)(ctx)
	kit.note_request(c.steps, "ask", run * 10 + attempt)
	c.answer.run, c.answer.attempt, c.answer.open = run, attempt, open
	return c.answer, 0, true
}

control_step :: proc(s: ^kit.Session, user: rawptr) -> int {
	c := (^Control)(user)
	switch c.mode {
	case .Runs: return follow_runs(ask_noted, c, c.memory)
	case .Damaged: return 0 if report_damaged(nil, c.health, 0, c.memory) else 1
	case .Log: return 0 if report_log(c.log, c.memory) else 1
	}
	return 1
}

// Refused memory at every place of the live steps, and each of them whole.
// check.py holds what each must have done.
refusals_stop_the_steps :: proc() -> bool {
	steps := [?]string{"a", "q"}
	attempts: [2]timeline_screen.Step_Row
	attempts[0].phase, attempts[1].phase = .Done, .Running
	events: [2]timeline_screen.Event_Line
	events[0].row = {revision = 2, kind = .Reserve}
	events[1].row = {revision = 3, kind = .Dispatch}
	output := [?]string{"answer"}
	answer := timeline_screen.Data{steps = steps[:], attempts = attempts[:], events = events[:], output = .Shown, lines = output[:]}
	health := appmodel.Health{failed = true}
	appmodel.problem_set(&health.problem, "The journal of run 2 is damaged.")
	entries: [2]operations_screen.Entry
	set_text(&entries[0].name, "watch")
	set_text(&entries[0].event, "started")
	set_text(&entries[1].name, "feed")
	set_text(&entries[1].event, "restarted")
	set_text(&entries[1].detail, "exit")
	log := operations_screen.Data{entries = entries[:], skipped = 1}
	// A run line makes two arrays, then one text for each event; a log line one
	// array and one text for each entry.
	cases := [?]struct {
		name:         string,
		mode:         Control_Mode,
		build, write: int,
	}{
		{"phases array", .Runs, 0, kit.ALL},
		{"events array", .Runs, 1, kit.ALL},
		{"second event text", .Runs, 3, kit.ALL},
		{"run line", .Runs, kit.ALL, 0},
		{"runs whole", .Runs, kit.ALL, kit.ALL},
		{"problem copy", .Damaged, 0, kit.ALL},
		{"problem line", .Damaged, kit.ALL, 0},
		{"damaged whole", .Damaged, kit.ALL, kit.ALL},
		{"entries array", .Log, 0, kit.ALL},
		{"second entry text", .Log, 2, kit.ALL},
		{"log line", .Log, kit.ALL, 0},
		{"log whole", .Log, kit.ALL, kit.ALL},
	}
	for c in cases {
		short: kit.Short
		noted: kit.Steps
		control := Control{
			mode = c.mode,
			memory = kit.short_memory(&short, c.build, c.write),
			steps = &noted,
			answer = &answer,
			health = &health,
			log = &log,
		}
		if !kit.traced(c.name, LIVE, control_step, &control, &noted) {return false}
	}
	// A line that is not written whole, after a prefix or at its LF, stops the
	// steps before the next request. whole: the lines before the faulted one.
	faults := [?]struct {
		name:          string,
		mode:          Control_Mode,
		whole, prefix: int,
		step:          int,
	}{
		{"run cut", .Runs, 0, 5, max(int)},
		{"run unended", .Runs, 0, kit.ALL, max(int)},
		{"output unended", .Runs, 1, kit.ALL, max(int)},
		{"damaged cut", .Damaged, 0, 5, max(int)},
		{"damaged unended", .Damaged, 0, kit.ALL, max(int)},
		{"log cut", .Log, 0, 5, max(int)},
		{"log unended", .Log, 0, kit.ALL, max(int)},
		{"short writes", .Log, kit.ALL, 0, 3},
	}
	for c in faults {
		noted: kit.Steps
		writer := kit.Faulty{whole = c.whole, prefix = c.prefix, step = c.step}
		control := Control{
			mode = c.mode,
			memory = kit.live_memory(),
			steps = &noted,
			answer = &answer,
			health = &health,
			log = &log,
		}
		control.memory.out = kit.faulty(&writer)
		if !kit.traced(c.name, LIVE, control_step, &control, &noted) {return false}
	}
	return true
}
