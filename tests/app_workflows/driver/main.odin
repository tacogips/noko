#+build darwin
// Driver of tests/app_workflows/check.py. Every mode prints one JSON object per
// line and judges nothing: the expected values are in check.py. No window is
// ever shown and HOME must be a private folder directly in the given scratch
// folder.
//
// usage: driver pixels|real|busy|records|session|catalog-desktop|catalog-seed SCRATCH
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:reflect"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import flows_screen "../../../odin/appscreens/flows"
import flowcanvas "../../../odin/appscreens/flows/canvas"
import appshell "../../../odin/appshell"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import kit "../../app_shell/kit"

WAIT :: 60 * time.Second
// The live session: the periods of a visible window.
LIVE :: kit.Config{grace_ms = 30_000, visible = true}

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) < 2 {return fail("expected a driver mode and scratch path")}
	switch args[0] {
	case "catalog-readback", "catalog-readback-refused", "catalog-readback-unconfirmed":
		if len(args) != 5 {return fail("catalog readback requires a snapshot and both plan digests")}
	case:
		if len(args) != 2 {return fail("expected a driver mode and scratch path")}
	}
	home := string(posix.getenv("HOME"))
	if why := kit.check_home(home, args[1], context.temp_allocator); why != .None {
		fmt.eprintfln("driver: HOME refused: %v", why)
		return 1
	}
	switch args[0] {
	case "pixels": return pixels()
	case "real": return real(home)
	case "catalog-live", "catalog-fanout": return catalog_desktop_live_launch(home, args[0] == "catalog-fanout")
	case "catalog-desktop": return catalog_desktop(home, args[1])
	case "catalog-seed": return catalog_desktop_seed(home)
	case "catalog-readback": return catalog_desktop_readback(home, args[2], args[3], args[4], .Completed)
	case "catalog-readback-refused": return catalog_desktop_readback(home, args[2], args[3], args[4], .None)
	case "catalog-readback-unconfirmed": return catalog_desktop_readback(home, args[2], args[3], args[4], .Committed)
	case "busy": return busy(home)
	case "records": return records()
	case "session": return kit.session_control({LIVE}, home, args[1])
	}
	return fail("unknown mode")
}

emit :: proc(value: any) -> bool {
	return kit.emit(value, context.temp_allocator)
}

// ---- pixels ------------------------------------------------------------------

nap :: proc(user: rawptr, wait_ms: int) -> bool {
	time.sleep(time.Millisecond)
	return true
}

Spec :: struct {
	workflows, packages: int,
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

// prefix and number, formatted here and copied into a: the whole name or none.
label :: proc(a: mem.Allocator, format: string, number: int) -> (string, bool) {
	text: [32]u8
	out, err := strings.clone(fmt.bprintf(text[:], format, number), a)
	return out, err == nil
}

// Publishes a list of workflows with the graph of the first one, and a list of
// packages. tall: 11 steps in one layer, so that the world is higher than the
// canvas and the lower steps must be cut. A draft that lacks anything is given
// up and nothing is published. denial refuses one of its names, for a control.
publish :: proc(hub: ^appmodel.Hub, spec: Spec, tall: bool, denial: ^Denial = nil) -> (published: bool) {
	snapshot, draft, ok := appmodel.snapshot_begin(hub)
	if !ok {return false}
	whole := false
	// safety: publish owns the draft until hub_publish takes it.
	defer if !whole {appmodel.snapshot_free(snapshot, hub.allocator)}
	data, made := appmodel.draft_new(&draft, flows_screen.Data)
	a := draft.allocator
	names := a
	if denial != nil {
		denial.backing = a
		names = denying(denial)
	}
	rows, rerr := make([]flows_screen.Workflow, spec.workflows, a)
	packages, perr := make([]flows_screen.Package, spec.packages, a)
	if !made || rerr != nil || perr != nil {return false}
	for &row, i in rows {
		id := label(names, "flow%04d", i) or_return
		row = {key = u64(i + 1), id = id, sequence = 1}
	}
	for &p, i in packages {
		name := label(names, "pkg%04d", i) or_return
		p = {key = u64(i + 1), offer = u64(i + 1) << 32 | 1, name = name, offered = "1.0.0", offers = 1, state = .Offered}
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
	if eerr != nil || lerr != nil || serr != nil {return false}
	for p, i in pairs {edges[i] = {from = p.x, to = p.y}}
	world, laid := flowcanvas.layout(steps, 0, edges, places)
	if !laid {return false}
	for &s, i in list {
		name := label(names, "step%02d", i) or_return
		s = {name = name, kind = .Agent, place = places[i]}
	}
	data.workflows, data.packages = rows, packages
	data.offered = spec.packages // every one is offered, none installed
	data.wanted = 1 // the workflow of the graph below
	data.notes[.Workflows].ready = true
	data.notes[.Installed].ready = true
	data.notes[.Offered].ready = true
	data.graph = {key = 1, row_sequence = 1, sequence = 1, active = true, world = world, steps = list, edges = edges}
	whole = true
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
	held_workflows:       int, // in the model the capture drew
	held_packages:        int,
}

shot :: proc(sh: ^appshell.Shell, scale: int, name: string, kind: u64) -> bool {
	p, err := appshell.shell_capture(sh, 1380, 840, f64(scale))
	if err != .None {
		fmt.eprintfln("driver: capture failed: %v", err)
		return false
	}
	defer paint.release(&p)
	// Only its length is read, and nothing newer is taken.
	data, held := appmodel.model_data(&sh.model, flows_screen.SCREEN.source.id, flows_screen.Data)
	if !held {
		fmt.eprintln("driver: the capture holds no workflows")
		return false
	}
	// The bar of the first step of the demo graph at 100 %: x 561 to 565, y 296
	// to 360.
	return emit(Shot{
		shot = name, scale = scale, width = p.width, height = p.height,
		bar = pixel(&p, 563 * scale, 328 * scale), canvas = pixel(&p, 210 * scale, 5 * scale),
		rows = targets(sh, kind), commands = len(ui.window_commands(&sh.scene)),
		strip_ink = strip_ink(&p, scale), held_workflows = len(data.workflows), held_packages = len(data.packages),
	})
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

data_of :: proc(s: ^kit.Session) -> (^flows_screen.Data, bool) {
	return appmodel.model_data(&s.model, "flows", flows_screen.Data)
}

// What the newest snapshot holds, ok false when there is none.
Take :: proc(user: rawptr) -> (^flows_screen.Data, bool)

// Takes until the data satisfies ready. False when limit passed first.
wait_for :: proc(user: rawptr, take: Take, ready: proc(d: ^flows_screen.Data) -> bool, limit: time.Duration) -> (^flows_screen.Data, bool) {
	start := time.tick_now()
	for time.tick_since(start) < limit {
		if data, ok := take(user); ok && ready(data) {return data, true}
		time.sleep(10 * time.Millisecond)
	}
	return nil, false
}

// user: the ^kit.Session.
take_model :: proc(user: rawptr) -> (^flows_screen.Data, bool) {
	s := (^kit.Session)(user)
	_ = appmodel.model_take(&s.model)
	return data_of(s)
}

wait_until :: proc(s: ^kit.Session, ready: proc(d: ^flows_screen.Data) -> bool) -> (^flows_screen.Data, bool) {
	return wait_for(s, take_model, ready, WAIT)
}

// The install ran and both listings were tried again. The driver installs once,
// so any serial is the one of its install.
install_relisted :: proc(d: ^flows_screen.Data) -> bool {
	return d.result.serial > 0 && d.result.relisted
}

Listing_Line :: struct {
	workflows: []string,
	problems:  [3]string,
	packages:  []string, // "name state"
}

// The builders make a whole line or none: its lists are of a, its texts are
// borrowed from d until the next model_take.
listing_line :: proc(d: ^flows_screen.Data, a: mem.Allocator) -> (Listing_Line, bool) {
	workflows, werr := make([]string, len(d.workflows), a)
	packages, perr := make([]string, len(d.packages), a)
	if werr != nil || perr != nil {return {}, false}
	for w, i in d.workflows {workflows[i] = w.id}
	for p, i in d.packages {
		text, err := strings.concatenate({p.name, " ", reflect.enum_string(p.state)}, a)
		if err != nil {return {}, false}
		packages[i] = text
	}
	problems := [3]string{d.notes[.Workflows].problem, d.notes[.Installed].problem, d.notes[.Offered].problem}
	return {workflows = workflows, problems = problems, packages = packages}, true
}

print_data :: proc(d: ^flows_screen.Data) -> bool {
	line, ok := listing_line(d, context.temp_allocator)
	return ok && emit(line)
}

Graph_Line :: struct {
	graph:  string,
	layers: []u16,
}

// The workflow whose graph was asked for, at the version of its row. Scalars
// only, so that it lives through model_take.
Wanted :: struct {
	key:      u64,
	sequence: i64,
}

// The row of the asked workflow, only while the graph that is shown is its graph
// at its version.
wanted_row :: proc(d: ^flows_screen.Data, wanted: Wanted) -> (^flows_screen.Workflow, bool) {
	if d.wanted != wanted.key || d.graph.key != wanted.key {return nil, false}
	if d.graph.row_sequence != wanted.sequence || d.graph.sequence != wanted.sequence {return nil, false}
	for &row in d.workflows {
		if row.key == wanted.key && row.sequence == wanted.sequence {return &row, true}
	}
	return nil, false
}

// The line of the asked graph, named by its own row.
graph_line :: proc(d: ^flows_screen.Data, wanted: Wanted, a: mem.Allocator) -> (Graph_Line, bool) {
	row, shown := wanted_row(d, wanted)
	if !shown {return {}, false}
	layers, err := make([]u16, len(d.graph.steps), a)
	if err != nil {return {}, false}
	for step, i in d.graph.steps {layers[i] = step.place.layer}
	return {graph = row.id, layers = layers}, true
}

// Takes snapshots until the asked graph is shown, or WAIT passed.
wait_graph :: proc(s: ^kit.Session, wanted: Wanted) -> (^flows_screen.Data, bool) {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appmodel.model_take(&s.model)
		if data, ok := data_of(s); ok {
			if _, shown := wanted_row(data, wanted); shown {return data, true}
		}
		time.sleep(10 * time.Millisecond)
	}
	return nil, false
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

// The first read: its line, and only then Show of "wave" when it is listed.
// wave.key is 0 when it is not. d is borrowed until the next model_take.
show_wave :: proc(d: ^flows_screen.Data, memory: kit.Memory, act: kit.Act, ctx: rawptr) -> (wave: Wanted, ok: bool) {
	line, built := listing_line(d, memory.build)
	if !built || !kit.emit_step(line, memory) {return {}, false}
	for w in d.workflows {
		if w.id == "wave" {wave = {w.key, w.sequence}}
	}
	if wave.key != 0 && !act(ctx, flows_screen.VERB_SHOW, wave.key) {return {}, false}
	return wave, true
}

// The line of the shown graph of wave, and only then Install of "app" when it is
// offered. wave.key == 0: no graph was asked for. asked: Install was requested.
install_app :: proc(d: ^flows_screen.Data, wave: Wanted, memory: kit.Memory, act: kit.Act, ctx: rawptr) -> (asked: bool, ok: bool) {
	if wave.key != 0 {
		line, built := graph_line(d, wave, memory.build)
		if !built || !kit.emit_step(line, memory) {return false, false}
	}
	app: u64
	for p in d.packages {
		if p.name == "app" && p.state == .Offered {app = p.offer}
	}
	if app == 0 {return false, true}
	if !act(ctx, flows_screen.VERB_INSTALL, app) {return false, false}
	return true, true
}

// ctx: the ^kit.Session.
post_hub :: proc(ctx: rawptr, verb: u8, key: u64) -> bool {
	s := (^kit.Session)(ctx)
	_, posted := appmodel.hub_post(s.hub, 0, verb, key)
	if !posted {fmt.eprintfln("driver: verb %d was refused", verb)}
	return posted
}

// The first read, the graph of "wave" if it is listed, then an install of "app"
// if it is offered.
follow :: proc(s: ^kit.Session, user: rawptr) -> int {
	data, ok := wait_until(s, first_read)
	if !ok {return fail("nothing was read")}
	wave, listed := show_wave(data, kit.live_memory(), post_hub, s)
	if !listed {return 1}
	if wave.key != 0 {
		data, ok = wait_graph(s, wave)
		if !ok {return fail("no graph")}
	}
	asked, installed := install_app(data, wave, kit.live_memory(), post_hub, s)
	if !installed {return 1}
	if !asked {return 0}
	after, done := wait_until(s, install_relisted)
	if !done {return fail("the listings were not read again")}
	if !emit(Result_Line{reflect.enum_string(after.result.code), after.result.text}) {return 1}
	return 0 if print_data(after) else 1
}

session :: proc(home: string, body: proc(s: ^kit.Session, user: rawptr) -> int) -> int {
	sources := [?]appmodel.Source{flows_screen.SCREEN.source}
	code, _ := kit.session_run(kit.production(), LIVE, {home = home}, sources[:], body, nil)
	return code
}

real :: proc(home: string) -> int {
	return session(home, follow)
}

Unlock_Line :: struct {
	unlock: bool,
}

// The catalog is locked by check.py: the problem, then the rows after it goes.
follow_busy :: proc(s: ^kit.Session, user: rawptr) -> int {
	data, ok := wait_until(s, proc(d: ^flows_screen.Data) -> bool {return d.notes[.Workflows].problem != ""})
	if !ok {return fail("no problem was reported")}
	if !print_data(data) {return 1}
	if !emit(Unlock_Line{true}) {return 1}
	data, ok = wait_until(s, proc(d: ^flows_screen.Data) -> bool {return d.notes[.Workflows].problem == "" && len(d.workflows) > 0})
	if !ok {return fail("the rows did not come back")}
	return 0 if print_data(data) else 1
}

busy :: proc(home: string) -> int {
	return session(home, follow_busy)
}

// ---- which graph is reported, and records under refused memory ---------------

Case_Line :: struct {
	name:  string `json:"case"`,
	shown: bool,
}

Refused_Line :: struct {
	builder: string,
	refused: int,
}

// How many requests for memory a builder makes, each refused in turn without a
// record. check.py holds the expected lines.
refused_line :: proc(builder: string, ctx: rawptr, build: proc(ctx: rawptr, a: mem.Allocator) -> bool) -> bool {
	count, ok := kit.refusals(ctx, build)
	return ok && emit(Refused_Line{builder, count})
}

ASKED :: Wanted{key = 2, sequence = 3}

records :: proc() -> int {
	a := context.temp_allocator
	rows := [?]flows_screen.Workflow{{key = 1, id = "daily", sequence = 1}, {key = 2, id = "wave", sequence = 3}}
	steps: [3]flows_screen.Step
	for &step, i in steps {step.place.layer = u16(i)}

	// Another workflow's graph with the same layers, an older version of the
	// asked one, then the asked one.
	cases := [?]struct {
		name:     string,
		key:      u64,
		sequence: i64,
	}{{"another graph", 1, 1}, {"a stale version", 2, 2}, {"the asked graph", 2, 3}}
	shown: flows_screen.Data
	shown.workflows = rows[:]
	for c in cases {
		shown.wanted = c.key
		shown.graph = {key = c.key, row_sequence = c.sequence, sequence = c.sequence, steps = steps[:]}
		_, ok := graph_line(&shown, ASKED, a)
		if !emit(Case_Line{c.name, ok}) {return 1}
	}
	if !refused_line("graph", &shown, proc(ctx: rawptr, a: mem.Allocator) -> bool {
		_, ok := graph_line((^flows_screen.Data)(ctx), ASKED, a)
		return ok
	}) {return 1}
	graph, made := graph_line(&shown, ASKED, a)
	if !made || !emit(graph) {return 1}

	packages := [?]flows_screen.Package{{name = "app", state = .Offered}, {name = "lib", state = .Installed}}
	listed: flows_screen.Data
	listed.workflows, listed.packages = rows[:], packages[:]
	empty: flows_screen.Data
	for data, i in ([?]^flows_screen.Data{&listed, &empty}) {
		if !refused_line("listing" if i == 0 else "empty listing", data, proc(ctx: rawptr, a: mem.Allocator) -> bool {
			_, ok := listing_line((^flows_screen.Data)(ctx), a)
			return ok
		}) {return 1}
		if !print_data(data) {return 1}
	}

	// A line that cannot be serialized is not written at all.
	none := kit.Refusing{backing = a}
	written := kit.emit(graph, kit.refusing(&none))
	if !emit(Refused_Line{"serialization", 0 if written else 1}) {return 1}
	if !waits_for_both_listings() || !names_are_whole_or_nothing() {return 1}
	return 0 if refusals_stop_the_steps() else 1
}

// ---- the names of the synthetic list -----------------------------------------

Dropped_Line :: struct {
	family:    string,
	published: bool,
}

Labels_Line :: struct {
	workflows:     int,
	last_workflow: string,
	packages:      int,
	last_package:  string,
	steps:         int,
	last_step:     string,
}

// The last name of each family, far off the screen, refused: the model takes
// nothing. Then the whole list, with its last names.
names_are_whole_or_nothing :: proc() -> bool {
	sources := [?]appmodel.Source{flows_screen.SCREEN.source}
	hub, made := appmodel.hub_create({}, sources[:], context.allocator)
	if !made {return false}
	defer appmodel.hub_destroy(hub)
	model := appmodel.Model{hub = hub}
	defer appmodel.model_destroy(&model)
	spec := Spec{workflows = 4096, packages = 2048}
	// Names are asked for in this order; the demo graph has 7 steps.
	cases := [?]struct {
		family: string,
		at:     int,
	}{{"workflow", 4095}, {"package", 4096 + 2047}, {"step", 4096 + 2048 + 6}}
	for c in cases {
		denial := Denial{at = c.at}
		published := publish(hub, spec, false, &denial)
		if !emit(Dropped_Line{c.family, published || appmodel.model_take(&model) != {}}) {return false}
	}
	if !publish(hub, spec, false) || appmodel.model_take(&model) != {0} {return false}
	data, ok := appmodel.model_data(&model, "flows", flows_screen.Data)
	if !ok || len(data.workflows) == 0 || len(data.packages) == 0 || len(data.graph.steps) == 0 {return false}
	return emit(Labels_Line{
		len(data.workflows), data.workflows[len(data.workflows) - 1].id,
		len(data.packages), data.packages[len(data.packages) - 1].name,
		len(data.graph.steps), data.graph.steps[len(data.graph.steps) - 1].name,
	})
}

// ---- the wait for an install's listings --------------------------------------

// The result is there from the first take; Offered is held back until take
// number `after`, never when 0.
Held_Back :: struct {
	early, late: flows_screen.Data,
	after, takes: int,
}

held_take :: proc(user: rawptr) -> (^flows_screen.Data, bool) {
	h := (^Held_Back)(user)
	h.takes += 1
	return &h.late if h.after > 0 && h.takes >= h.after else &h.early, true
}

// The wait fails at its limit on the intermediate result and ends on the
// complete one.
waits_for_both_listings :: proc() -> bool {
	held := Held_Back{}
	held.early.result = {serial = 1}
	held.late.result = {serial = 1, relisted = true}
	_, done := wait_for(&held, held_take, install_relisted, 50 * time.Millisecond)
	if !emit(Case_Line{"offered held back", done}) {return false}
	held.after, held.takes = 3, 0
	_, done = wait_for(&held, held_take, install_relisted, WAIT)
	return emit(Case_Line{"offered after installed", done && held.takes == 3})
}

// ---- the steps of follow under refused memory --------------------------------

// What follow's two steps run on in a control.
Control :: struct {
	data:    ^flows_screen.Data, // lifetime: owned by the caller of traced
	listing: kit.Memory,
	graph:   kit.Memory,
	steps:   ^kit.Steps, // lifetime: owned by the caller of traced
}

note_post :: proc(ctx: rawptr, verb: u8, key: u64) -> bool {
	kit.note_request((^kit.Steps)(ctx), "show" if verb == flows_screen.VERB_SHOW else "install", key)
	return true
}

follow_control :: proc(s: ^kit.Session, user: rawptr) -> int {
	c := (^Control)(user)
	wave, listed := show_wave(c.data, c.listing, note_post, c.steps)
	if !listed {return 1}
	_, installed := install_app(c.data, wave, c.graph, note_post, c.steps)
	return 0 if installed else 1
}

// Refused memory at every place of the two steps, then both of them whole.
// check.py holds what each must have done.
refusals_stop_the_steps :: proc() -> bool {
	rows := [?]flows_screen.Workflow{{key = 1, id = "daily", sequence = 1}, {key = 2, id = "wave", sequence = 3}}
	packages := [?]flows_screen.Package{{name = "app", state = .Offered, offer = 9}, {name = "lib", state = .Installed}}
	steps: [3]flows_screen.Step
	for &step, i in steps {step.place.layer = u16(i)}
	data: flows_screen.Data
	data.workflows, data.packages = rows[:], packages[:]
	data.wanted = ASKED.key
	data.graph = {key = ASKED.key, row_sequence = ASKED.sequence, sequence = ASKED.sequence, steps = steps[:]}
	// The listing makes two arrays, then one text for each package.
	cases := [?]struct {
		name:                                           string,
		listing_build, listing_write, graph_build, graph_write: int,
	}{
		{"listing array", 0, kit.ALL, kit.ALL, kit.ALL},
		{"second package text", 3, kit.ALL, kit.ALL, kit.ALL},
		{"listing line", kit.ALL, 0, kit.ALL, kit.ALL},
		{"graph layers", kit.ALL, kit.ALL, 0, kit.ALL},
		{"graph line", kit.ALL, kit.ALL, kit.ALL, 0},
		{"nothing refused", kit.ALL, kit.ALL, kit.ALL, kit.ALL},
	}
	for c in cases {
		listing, graph: kit.Short
		noted: kit.Steps
		control := Control{
			data = &data,
			listing = kit.short_memory(&listing, c.listing_build, c.listing_write),
			graph = kit.short_memory(&graph, c.graph_build, c.graph_write),
			steps = &noted,
		}
		if !kit.traced(c.name, LIVE, follow_control, &control, &noted) {return false}
	}
	return output_faults_stop_the_steps(&data)
}

// A line that is not written whole, after a prefix or at its LF, stops the steps
// before the request that depends on it. Short writes that go on do not.
output_faults_stop_the_steps :: proc(data: ^flows_screen.Data) -> bool {
	cut := kit.Faulty{prefix = 5, step = max(int)}
	unended := kit.Faulty{prefix = kit.ALL, step = max(int)}
	stalled := kit.Faulty{prefix = 5, step = max(int), stalls = true}
	cases := [?]struct {
		name:           string,
		listing, graph: kit.Faulty,
	}{
		{"listing cut", cut, {whole = kit.ALL, step = max(int)}},
		{"listing unended", unended, {whole = kit.ALL, step = max(int)}},
		{"listing stalled", stalled, {whole = kit.ALL, step = max(int)}},
		{"graph cut", {whole = kit.ALL, step = max(int)}, cut},
		{"graph unended", {whole = kit.ALL, step = max(int)}, unended},
		{"short writes", kit.short_writes(), kit.short_writes()},
	}
	for &c in cases {
		noted: kit.Steps
		control := Control{data = data, listing = kit.live_memory(), graph = kit.live_memory(), steps = &noted}
		control.listing.out = kit.faulty(&c.listing)
		control.graph.out = kit.faulty(&c.graph)
		if !kit.traced(c.name, LIVE, follow_control, &control, &noted) {return false}
	}
	return interrupted_writes(data)
}

// A write that is interrupted a few times goes on where it was; past the limit
// of the adapter it fails like any write and stops the steps.
interrupted_writes :: proc(data: ^flows_screen.Data) -> bool {
	PAST :: kit.MOST_INTERRUPTS + 1
	clear := kit.Interrupting{prefix = kit.ALL}
	cases := [?]struct {
		name:           string,
		listing, graph: kit.Interrupting,
	}{
		{"interrupted once", {prefix = 5, times = 1}, {prefix = kit.ALL, times = 1}},
		{"interrupted to the limit", {prefix = 5, times = kit.MOST_INTERRUPTS}, clear},
		{"listing interrupted past the limit", {prefix = 5, times = PAST, discards = true}, clear},
		{"listing end interrupted past the limit", {prefix = kit.ALL, times = PAST, discards = true}, clear},
		{"graph interrupted past the limit", clear, {prefix = 5, times = PAST, discards = true}},
		{"graph end interrupted past the limit", clear, {prefix = kit.ALL, times = PAST, discards = true}},
	}
	for &c in cases {
		noted: kit.Steps
		control := Control{data = data, listing = kit.live_memory(), graph = kit.live_memory(), steps = &noted}
		control.listing.out = kit.interrupting(&c.listing)
		control.graph.out = kit.interrupting(&c.graph)
		if !kit.traced(c.name, LIVE, follow_control, &control, &noted) {return false}
		// Every interruption of the case was met.
		if c.listing.times != 0 || c.graph.times != 0 {return false}
	}
	return true
}
