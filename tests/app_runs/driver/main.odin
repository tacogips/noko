#+build darwin
// Driver of tests/app_runs/check.py. Every mode prints one JSON object per line
// and judges nothing: the expected values are in check.py. No window is ever
// shown and HOME must lie below the given scratch folder.
//
// usage: driver pixels|runs|damaged|log SCRATCH
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import operations_screen "../../../odin/appscreens/operations"
import runs_screen "../../../odin/appscreens/runs"
import timeline_screen "../../../odin/appscreens/timeline"
import runtrace "../../../odin/appscreens/timeline/trace"
import appservice "../../../odin/appservice"
import appshell "../../../odin/appshell"
import runhost "../../../odin/runhost"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

WAIT :: 30 * time.Second

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return fail("usage: driver pixels|runs|damaged|log SCRATCH")}
	home := string(posix.getenv("HOME"))
	below := strings.concatenate({args[1], "/"}, context.temp_allocator)
	if !strings.has_prefix(home, below) {return fail("HOME is not below the scratch folder")}
	switch args[0] {
	case "pixels": return pixels()
	case "runs": return runs(home)
	case "damaged": return damaged(home)
	case "log": return service_log(home)
	}
	return fail("unknown mode")
}

print :: proc(value: any) -> bool {
	bytes, err := json.marshal(value, {}, context.temp_allocator)
	if err != nil {return false}
	fmt.println(string(bytes))
	return true
}

// ---- pixels ------------------------------------------------------------------

Shot :: struct {
	shot:                                string,
	scale, width, height:                int,
	row1, row2, row1_far, row2_far:      [4]int,
	run_rows, event_rows, commands, labels: int,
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
	out := Shot{shot = name, scale = scale, width = p.width, height = p.height}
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
	return print(out)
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

App :: struct {
	supervisor: ^appservice.Supervisor,
	hub:        ^appmodel.Hub,
	model:      appmodel.Model,
}

start :: proc(app: ^App, home: string) -> bool {
	supervisor, opened := appservice.open(posix.FD(-1), appservice.DEFAULT_TIMING, context.allocator)
	if !opened {return false}
	sources := [?]appmodel.Source{runs_screen.SCREEN.source, timeline_screen.SCREEN.source, operations_screen.SCREEN.source}
	hub, made := appmodel.hub_create({home = home}, sources[:], context.allocator)
	if !made {return false}
	app.supervisor, app.hub, app.model = supervisor, hub, {hub = hub}
	return appservice.spawn(supervisor, appmodel.hub_service(hub)) == .None
}

// The process ends afterwards: a worker that did not stop keeps the hub.
stop :: proc(app: ^App) -> bool {
	if !appservice.shutdown(app.supervisor, 10_000) {return false}
	appmodel.model_destroy(&app.model)
	appmodel.hub_destroy(app.hub)
	return true
}

timeline_data :: proc(app: ^App) -> (^timeline_screen.Data, bool) {
	_ = appmodel.model_take(&app.model)
	return appmodel.model_data(&app.model, "timeline", timeline_screen.Data)
}

wait_first :: proc(app: ^App) -> (run: u64, ok: bool) {
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		if data, has := timeline_data(app); has {return data.run, true}
		time.sleep(10 * time.Millisecond)
	}
	return 0, false
}

// Posts the key and waits for its outcome.
post :: proc(app: ^App, run, attempt: u64) -> (code: int, ok: bool) {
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

show_run :: proc(app: ^App, run: u64, open: bool) -> bool {
	code, ok := post(app, run, 0)
	if !ok {return false}
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		data, has := timeline_data(app)
		if has && data.run == run && data.attempt == 0 && data.recorded && (data.open if open else data.ending != .None) {
			phases := make([]string, len(data.attempts), context.temp_allocator)
			for row, i in data.attempts {phases[i] = fmt.tprint(row.phase)}
			events := make([]string, len(data.events), context.temp_allocator)
			for line, i in data.events {
				names := runhost.event_row_names(line.row)
				events[i] = fmt.tprintf("%s|%s|%s", names.kind, names.outcome, names.cause)
			}
			return print(Run_Line{run = run, code = code, names = data.steps, phases = phases, events = events, open = data.open})
		}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

show_output :: proc(app: ^App, run, attempt: u64) -> bool {
	code, ok := post(app, run, attempt)
	if !ok {return false}
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		data, has := timeline_data(app)
		if has && data.run == run && data.attempt == attempt {
			return print(Output_Line{run = run, attempt = attempt, code = code, output = fmt.tprint(data.output), lines = data.lines})
		}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

// Runs 1 and 2 have ended and run 3 is held by its agent; check.py made them.
follow :: proc(app: ^App) -> int {
	first, ok := wait_first(app)
	if !ok {return fail("no first snapshot")}
	if !print(struct {first: u64}{first}) {return 1}
	if !show_run(app, 1, false) || !show_output(app, 1, 1) {return fail("run 1 was not shown")}
	if !show_run(app, 2, false) || !show_output(app, 2, 1) || !show_output(app, 2, 2) {return fail("run 2 was not shown")}
	if !show_run(app, 3, true) || !show_output(app, 3, 2) {return fail("run 3 was not shown")}
	return 0
}

runs :: proc(home: string) -> int {
	app: App
	if !start(&app, home) {return fail("no worker")}
	code := follow(&app)
	if !stop(&app) {return fail("the worker did not stop")}
	return code
}

Damaged_Line :: struct {
	code:    int,
	data:    bool,
	output:  string,
	lines:   int,
	problem: string,
}

// Attempt 2 of run 2 in a damaged copy: its data or the problem line.
damaged :: proc(home: string) -> int {
	app: App
	if !start(&app, home) {return fail("no worker")}
	out: Damaged_Line
	_, ok := wait_first(&app)
	code, posted := post(&app, 2, 2)
	if !ok || !posted {return fail("no answer")}
	out.code = code
	begun := time.tick_now()
	for time.tick_since(begun) < WAIT {
		data, has := timeline_data(&app)
		health := &app.model.health[TIMELINE]
		if has && data.run == 2 && data.attempt == 2 {
			out.data, out.output, out.lines = true, fmt.tprint(data.output), len(data.lines)
			break
		}
		if health.failed {
			out.problem = strings.clone(appmodel.problem_text(&health.problem), context.temp_allocator)
			break
		}
		time.sleep(10 * time.Millisecond)
	}
	printed := print(out)
	if !stop(&app) {return fail("the worker did not stop")}
	return 0 if printed else 1
}

Log_Line :: struct {
	entries: []string,
	skipped: int,
	absent:  bool,
}

service_log :: proc(home: string) -> int {
	app: App
	if !start(&app, home) {return fail("no worker")}
	printed := false
	begun := time.tick_now()
	for !printed && time.tick_since(begun) < WAIT {
		_ = appmodel.model_take(&app.model)
		data, has := appmodel.model_data(&app.model, "operations", operations_screen.Data)
		if !has {
			time.sleep(10 * time.Millisecond)
			continue
		}
		entries := make([]string, len(data.entries), context.temp_allocator)
		for &e, i in data.entries {
			entries[i] = fmt.tprintf(
				"%s|%s|%s",
				operations_screen.text_of(&e.name), operations_screen.text_of(&e.event), operations_screen.text_of(&e.detail),
			)
		}
		printed = print(Log_Line{entries = entries, skipped = data.skipped, absent = data.absent})
		if !printed {break}
	}
	if !stop(&app) {return fail("the worker did not stop")}
	return 0 if printed else fail("no log data")
}
