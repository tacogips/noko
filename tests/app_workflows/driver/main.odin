#+build darwin
// Driver of tests/app_workflows/check.py. Every mode prints one JSON object per
// line and judges nothing: the expected values are in check.py. No window is
// ever shown and HOME must lie below the given scratch folder.
//
// usage: driver pixels|real|busy SCRATCH
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import flows_screen "../../../odin/appscreens/flows"
import flowcanvas "../../../odin/appscreens/flows/canvas"
import appservice "../../../odin/appservice"
import appshell "../../../odin/appshell"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"

WAIT :: 60 * time.Second
QUIET :: 3 * time.Second

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return fail("usage: driver pixels|real|busy SCRATCH")}
	home := string(posix.getenv("HOME"))
	below := strings.concatenate({args[1], "/"}, context.temp_allocator)
	if !strings.has_prefix(home, below) {return fail("HOME is not below the scratch folder")}
	switch args[0] {
	case "pixels": return pixels()
	case "real": return real(home)
	case "busy": return busy(home)
	}
	return fail("unknown mode")
}

emit :: proc(value: any) {
	bytes, err := json.marshal(value, {}, context.temp_allocator)
	if err != nil {return}
	fmt.println(string(bytes))
}

// ---- pixels ------------------------------------------------------------------

nap :: proc(user: rawptr, wait_ms: int) -> bool {
	time.sleep(time.Millisecond)
	return true
}

Spec :: struct {
	workflows, packages: int,
}

// Publishes a list of workflows with the graph of the first one, and a list of
// packages. tall: 11 steps in one layer, so that the world is higher than the
// canvas and the lower steps must be cut.
publish :: proc(hub: ^appmodel.Hub, spec: Spec, tall: bool) -> bool {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	data, made := appmodel.draft_new(&draft, flows_screen.Data)
	a := draft.allocator
	rows, rerr := make([]flows_screen.Workflow, spec.workflows, a)
	packages, perr := make([]flows_screen.Package, spec.packages, a)
	if !made || rerr != nil || perr != nil {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	for &row, i in rows {
		row = {key = u64(i + 1), id = fmt.aprintf("flow%04d", i, allocator = a), sequence = 1}
	}
	for &p, i in packages {
		p = {key = u64(i + 1), offer = u64(i + 1) << 32 | 1, name = fmt.aprintf("pkg%04d", i, allocator = a), offered = "1.0.0", offers = 1, state = .Offered}
	}
	pairs: [][2]u16
	steps := 7
	demo := [?][2]u16{{0, 1}, {1, 2}, {1, 3}, {1, 4}, {2, 5}, {3, 5}, {4, 5}, {5, 6}}
	fan: [11][2]u16
	if tall {
		for i in 0 ..< 11 {fan[i] = {0, u16(i + 1)}}
		pairs, steps = fan[:], 12
	} else {
		pairs = demo[:]
	}
	edges, eerr := make([]flowcanvas.Edge, len(pairs), a)
	places, lerr := make([]flowcanvas.Place, steps, a)
	list, serr := make([]flows_screen.Step, steps, a)
	if eerr != nil || lerr != nil || serr != nil {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	for p, i in pairs {edges[i] = {from = p.x, to = p.y}}
	world, laid := flowcanvas.layout(steps, 0, edges, places)
	if !laid {
		appmodel.snapshot_free(snapshot, hub.allocator)
		return false
	}
	for &s, i in list {
		s = {name = fmt.aprintf("step%02d", i, allocator = a), kind = .Agent, place = places[i]}
	}
	data.workflows, data.packages = rows, packages
	data.offered = spec.packages // every one is offered, none installed
	data.wanted = 1 // the workflow of the graph below
	data.notes[.Workflows].ready = true
	data.notes[.Installed].ready = true
	data.notes[.Offered].ready = true
	data.graph = {key = 1, row_sequence = 1, sequence = 1, active = true, world = world, steps = list, edges = edges}
	appmodel.hub_publish(hub, 0, snapshot, draft)
	return true
}

// Channel order is BGRA.
pixel :: proc(p: ^paint.Pixels, x, y: int) -> [4]u8 {
	at := y * p.stride + x * 4
	return {p.data[at], p.data[at + 1], p.data[at + 2], p.data[at + 3]}
}

targets :: proc(sh: ^appshell.Shell, kind: u64) -> int {
	n := 0
	for c in ui.window_commands(&sh.scene) {
		if c.kind == .Target && u64(c.id) >> 56 == kind {n += 1}
	}
	return n
}

// Pixels of the map strip (y 683 to 811) outside the map (x 1168 to 1364) and
// left of its text's line that differ from the canvas colour at (522, 700).
strip_ink :: proc(p: ^paint.Pixels, scale: int) -> int {
	ground := pixel(p, 522 * scale, 700 * scale)
	n := 0
	for y in 683 * scale ..< 811 * scale {
		for x in 522 * scale ..< 1379 * scale {
			if x >= 1168 * scale && x < 1364 * scale {continue}
			got := pixel(p, x, y)
			for c, i in got {
				if abs(int(c) - int(ground[i])) > 1 {
					n += 1
					break
				}
			}
		}
	}
	return n
}

Shot :: struct {
	shot:                 string,
	scale, width, height: int,
	bar, canvas:          [4]u8,
	rows, commands:       int,
	strip_ink:            int,
}

shot :: proc(sh: ^appshell.Shell, scale: int, name: string, kind: u64) -> bool {
	p, err := appshell.shell_capture(sh, 1380, 840, f64(scale))
	if err != .None {
		fmt.eprintfln("driver: capture failed: %v", err)
		return false
	}
	defer paint.release(&p)
	// The bar of the first step of the demo graph at 100 %: x 561 to 565, y 296
	// to 360.
	emit(Shot{
		shot = name, scale = scale, width = p.width, height = p.height,
		bar = pixel(&p, 563 * scale, 328 * scale), canvas = pixel(&p, 210 * scale, 5 * scale),
		rows = targets(sh, kind), commands = len(ui.window_commands(&sh.scene)),
		strip_ink = strip_ink(&p, scale),
	})
	return true
}

click :: proc(sh: ^appshell.Shell, x, y: f64) {
	appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
}

pixels :: proc() -> int {
	screens := [?]appshell.Screen{flows_screen.SCREEN}
	sources := [?]appmodel.Source{flows_screen.SCREEN.source}
	// The sources are never opened: no worker runs in this mode.
	hub, made := appmodel.hub_create({}, sources[:], context.allocator)
	if !made {return fail("no hub")}
	defer appmodel.hub_destroy(hub)
	desk := appshell.Desk{pump = nap, config = {title = "Noko", width = 1380, height = 840}}
	sh, ok := appshell.shell_create(screens[:], hub, desk, context.allocator)
	if !ok {return fail("no shell")}
	defer appshell.shell_destroy(sh)
	// The hub takes the snapshot in a turn of the main thread.
	feed :: proc(hub: ^appmodel.Hub, sh: ^appshell.Shell, spec: Spec, tall: bool) -> bool {
		if !publish(hub, spec, tall) {return false}
		_ = appshell.shell_turn({phase = .Live}, sh)
		return true
	}
	if !feed(hub, sh, {workflows = 4096, packages = 2048}, false) {return fail("no memory")}
	if !shot(sh, 1, "list", 1) {return 1}
	click(sh, 300, 86) // the first workflow
	if !shot(sh, 1, "graph", 1) || !shot(sh, 2, "graph", 1) {return 1}
	appshell.shell_pointer(sh, {kind = .Down, x = 100, y = 812}) // theme
	appshell.shell_pointer(sh, {kind = .Up, x = 100, y = 812})
	if !shot(sh, 1, "dark", 1) || !shot(sh, 2, "dark", 1) {return 1}
	click(sh, 100, 812)
	if !feed(hub, sh, {workflows = 100, packages = 2048}, false) {return fail("no memory")}
	if !shot(sh, 1, "hundred", 1) {return 1}
	if !feed(hub, sh, {workflows = 4096, packages = 2048}, false) {return fail("no memory")}
	if !shot(sh, 1, "again", 1) {return 1}
	if !feed(hub, sh, {workflows = 4096, packages = 2048}, true) {return fail("no memory")}
	// The tall graph keeps the view of the same key: Reset goes to its entry.
	click(sh, 841, 132)
	// Up twice: a step of the second column now crosses the foot of the canvas.
	click(sh, 589, 132)
	click(sh, 589, 132)
	if !shot(sh, 1, "tall", 1) || !shot(sh, 2, "tall", 1) {return 1}
	click(sh, 1304, 32) // Packages
	if !shot(sh, 1, "packages", 2) {return 1}
	return 0
}

// ---- real store, hub and supervisor ------------------------------------------

Session :: struct {
	supervisor: ^appservice.Supervisor,
	hub:        ^appmodel.Hub,
	model:      appmodel.Model,
}

open_session :: proc(s: ^Session, home: string) -> bool {
	supervisor, opened := appservice.open(posix.FD(-1), appservice.DEFAULT_TIMING, context.allocator)
	if !opened {return false}
	sources := [?]appmodel.Source{flows_screen.SCREEN.source}
	hub, made := appmodel.hub_create({home = home}, sources[:], context.allocator)
	if !made {return false}
	appmodel.hub_set_visible(hub, true) // reads each second
	if appservice.spawn(supervisor, appmodel.hub_service(hub)) != .None {return false}
	s^ = {supervisor = supervisor, hub = hub, model = {hub = hub}}
	return true
}

close_session :: proc(s: ^Session) -> bool {
	// A worker that did not stop keeps the hub.
	if !appservice.shutdown(s.supervisor, 30_000) {return false}
	appmodel.model_destroy(&s.model)
	appmodel.hub_destroy(s.hub)
	return true
}

data_of :: proc(s: ^Session) -> (^flows_screen.Data, bool) {
	return appmodel.model_data(&s.model, "flows", flows_screen.Data)
}

// Takes snapshots until the data satisfies ready, or WAIT passed.
wait_until :: proc(s: ^Session, ready: proc(d: ^flows_screen.Data) -> bool) -> (^flows_screen.Data, bool) {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appmodel.model_take(&s.model)
		if data, ok := data_of(s); ok && ready(data) {return data, true}
		time.sleep(10 * time.Millisecond)
	}
	return nil, false
}

// Takes snapshots until none came for QUIET.
settle :: proc(s: ^Session) -> (^flows_screen.Data, bool) {
	start, last := time.tick_now(), time.tick_now()
	for time.tick_since(start) < WAIT && time.tick_since(last) < QUIET {
		if appmodel.model_take(&s.model) != {} {last = time.tick_now()}
		time.sleep(10 * time.Millisecond)
	}
	return data_of(s)
}

Listing_Line :: struct {
	workflows: []string,
	problems:  [3]string,
	packages:  []string, // "name state"
}

print_data :: proc(d: ^flows_screen.Data) {
	line: Listing_Line
	workflows := make([dynamic]string, context.temp_allocator)
	for w in d.workflows {append(&workflows, w.id)}
	packages := make([dynamic]string, context.temp_allocator)
	for p in d.packages {append(&packages, fmt.tprintf("%s %v", p.name, p.state))}
	line.workflows, line.packages = workflows[:], packages[:]
	line.problems = {d.notes[.Workflows].problem, d.notes[.Installed].problem, d.notes[.Offered].problem}
	emit(line)
}

Graph_Line :: struct {
	graph:  string,
	layers: []u16,
}

Result_Line :: struct {
	code, text: string,
}

// Each part was read, or says why it could not be.
first_read :: proc(d: ^flows_screen.Data) -> bool {
	for note in d.notes {
		if !note.ready && note.problem == "" {return false}
	}
	return true
}

// The first read, the graph of "wave" if it is listed, then an install of "app"
// if it is offered.
follow :: proc(s: ^Session) -> int {
	data, ok := wait_until(s, first_read)
	if !ok {return fail("nothing was read")}
	print_data(data)
	wave: u64
	for w in data.workflows {
		if w.id == "wave" {wave = w.key}
	}
	if wave != 0 {
		if _, posted := appmodel.hub_post(s.hub, 0, flows_screen.VERB_SHOW, wave); !posted {return fail("show refused")}
		shown, got := wait_until(s, proc(d: ^flows_screen.Data) -> bool {return d.graph.key != 0})
		if !got {return fail("no graph")}
		layers := make([dynamic]u16, context.temp_allocator)
		for step in shown.graph.steps {append(&layers, step.place.layer)}
		emit(Graph_Line{"wave", layers[:]})
	}
	app: u64
	if current, have := data_of(s); have {
		for p in current.packages {
			if p.name == "app" && p.state == .Offered {app = p.offer}
		}
	}
	if app == 0 {return 0}
	if _, posted := appmodel.hub_post(s.hub, 0, flows_screen.VERB_INSTALL, app); !posted {return fail("install refused")}
	if _, done := wait_until(s, proc(d: ^flows_screen.Data) -> bool {return d.result.serial > 0}); !done {return fail("no result")}
	after, got := settle(s)
	if !got {return fail("no data")}
	code := fmt.tprintf("%v", after.result.code)
	emit(Result_Line{code, after.result.text})
	print_data(after)
	return 0
}

real :: proc(home: string) -> int {
	s: Session
	if !open_session(&s, home) {return fail("no session")}
	code := follow(&s)
	// The process ends here: a worker that did not stop keeps the hub.
	if !close_session(&s) {return fail("the worker did not stop")}
	return code
}

// The catalog is locked by check.py: the problem, then the rows after it goes.
busy :: proc(home: string) -> int {
	s: Session
	if !open_session(&s, home) {return fail("no session")}
	code := 0
	if data, ok := wait_until(&s, proc(d: ^flows_screen.Data) -> bool {return d.notes[.Workflows].problem != ""}); ok {
		print_data(data)
	} else {
		code = fail("no problem was reported")
	}
	if code == 0 {
		fmt.println(`{"unlock":true}`)
		if data, ok := wait_until(&s, proc(d: ^flows_screen.Data) -> bool {return d.notes[.Workflows].problem == "" && len(d.workflows) > 0}); ok {
			print_data(data)
		} else {
			code = fail("the rows did not come back")
		}
	}
	if !close_session(&s) {return fail("the worker did not stop")}
	return code
}
