#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import topics "../../../odin/appscreens/topics"
import profiles "../../../odin/appscreens/profiles"
import appservice "../../../odin/appservice"
import appshell "../../../odin/appshell"
import lc "../../../odin/localconfig"
import workhost "../../../odin/workhost"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import status_item "../../../vendor/emaki/odin/gekko/status_item"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../../app_shell/kit"

WIDTH :: 1380
HEIGHT :: 840
WAIT :: 12 * time.Second
FILL :: u8(250)
// Source verbs are a different grammar from the rendered target kinds.
START_VERB :: u8(19)
REQUEST_VERB :: u8(21)
PRESENTED :: u8(22)
ALLOW_VERB :: u8(23)

when .Address in ODIN_SANITIZER_FLAGS {
	@(export, link_name = "__asan_version_mismatch_check_v8")
	asan_version_mismatch_check :: proc "c" () {}
}

// Fixtures only compose public callbacks. No screen or source state is cast
// or mutated. The service owns source state and the shell owns screen state.
Fixture :: struct {
	backing: mem.Allocator, // immutable after starting the feed
	arm_job_failure, fail_job, fail_draft, drain_barrier: bool, // atomic
	next_code: int, // atomic; 0 delegates, otherwise code + 1
	gate: Gate, // atomic
	blocked, release, release_entry: sync.Sema,
	hold_next: bool, // immutable
	allocations, draft_failures, entries, next_entries, waiting, results: int, // atomic
	presentations: int, // atomic
	selection_generation: u64, // atomic, used only by the Desktop runtime fixture
}

Gate :: enum int {None, Before_Act, After_Act, Before_Read, After_Fill, After_Failed_Read, After_Unchanged}
fixture: Fixture

wait_release :: proc() {
	sync.sema_post(&fixture.blocked)
	if !sync.sema_wait_with_timeout(&fixture.release, 2 * WAIT) {
		posix._exit(1)
	}
}

gate_at :: proc(point: Gate) {
	seen := sync.atomic_compare_exchange_strong_explicit(&fixture.gate, point, .None, .Acq_Rel, .Acquire)
	if seen == point {wait_release()}
}

observe_entry :: proc(_: rawptr, event: workhost.Task_Run_Entry) {
	sync.atomic_add_explicit(&fixture.entries, 1, .Acq_Rel)
	if event.step != "next" {return}
	sync.atomic_add_explicit(&fixture.next_entries, 1, .Acq_Rel)
	if fixture.hold_next && !sync.sema_wait_with_timeout(&fixture.release_entry, 2 * WAIT) {
		posix._exit(1)
	}
}

observe_result :: proc(_: rawptr, task, point: string) {
	if task != "task-1" {return}
	switch point {
	case "local-work-waiting": sync.atomic_add_explicit(&fixture.waiting, 1, .Acq_Rel)
	case "local-work-result": sync.atomic_add_explicit(&fixture.results, 1, .Acq_Rel)
	}
}

allocates :: proc(mode: mem.Allocator_Mode) -> bool {
	return mode == .Alloc || mode == .Alloc_Non_Zeroed || mode == .Resize || mode == .Resize_Non_Zeroed
}

source_allocate :: proc(_: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr,
	old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	if allocates(mode) && sync.atomic_exchange_explicit(&fixture.fail_job, false, .Acq_Rel) {
		sync.atomic_add_explicit(&fixture.allocations, 1, .Acq_Rel)
		return nil, .Out_Of_Memory
	}
	a := fixture.backing
	return a.procedure(a.data, mode, size, alignment, old, old_size, loc)
}

deny_draft :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr,
	old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	if allocates(mode) {
		sync.atomic_add_explicit(&fixture.draft_failures, 1, .Acq_Rel)
		return nil, .Out_Of_Memory
	}
	a := (^mem.Allocator)(data)
	return a.procedure(a.data, mode, size, alignment, old, old_size, loc)
}

source_open :: proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {
	return topics.SCREEN.source.open(env, {source_allocate, nil})
}

source_act :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	if action.verb == FILL {
		if action.key == appmodel.MAX_ACTIONS {
			sync.atomic_store_explicit(&fixture.drain_barrier, true, .Release)
		}
		return appmodel.CODE_UNSUPPORTED
	}
	if action.verb == PRESENTED {
		sync.atomic_add_explicit(&fixture.presentations, 1, .Acq_Rel)
	}
	gate_at(.Before_Act)
	injected := sync.atomic_exchange_explicit(&fixture.next_code, 0, .Acq_Rel)
	fault := action.verb >= START_VERB && action.verb <= REQUEST_VERB &&
		sync.atomic_exchange_explicit(&fixture.arm_job_failure, false, .Acq_Rel)
	if fault {sync.atomic_store_explicit(&fixture.fail_job, true, .Release)}
	code := u8(injected - 1) if injected != 0 else topics.SCREEN.source.act(state, action, stop)
	if fault {sync.atomic_store_explicit(&fixture.fail_job, false, .Release)}
	// The following read can be held after hub_finish_action has queued the
	// outcome. This produces an outcome-before-read without a timing race.
	if sync.atomic_load_explicit(&fixture.gate, .Acquire) == .After_Act {
		sync.atomic_store_explicit(&fixture.drain_barrier, true, .Release)
	}
	return code
}

source_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft,
	problem: ^appmodel.Problem) -> appmodel.Read_Status {
	gate_at(.Before_Read)
	if sync.atomic_exchange_explicit(&fixture.drain_barrier, false, .Acq_Rel) {
		gate_at(.After_Fill)
		gate_at(.After_Act)
	}
	if sync.atomic_exchange_explicit(&fixture.fail_draft, false, .Acq_Rel) {
		backing := draft.allocator
		// lifetime: the production read borrows the draft only for this call.
		draft.allocator = {deny_draft, &backing}
		status := topics.SCREEN.source.read(state, true, stop, draft, problem)
		draft.allocator = backing
		if status == .Failed {
			// Hold the next read after failed health is installed. The driver can
			// then observe it before allowing another publication.
			sync.atomic_store_explicit(&fixture.gate, .After_Failed_Read, .Release)
		}
		return status
	}
	if sync.atomic_load_explicit(&fixture.gate, .Acquire) == .After_Failed_Read {
		gate_at(.After_Failed_Read)
		// Feed the public source contract's Unchanged after a failed
		// publication. Keep the last good snapshot in the real model.
		sync.atomic_store_explicit(&fixture.gate, .After_Unchanged, .Release)
		return .Unchanged
	}
	gate_at(.After_Unchanged)
	return topics.SCREEN.source.read(state, full, stop, draft, problem)
}

Replay :: enum {None, Ticket, Key, Section, Selection, Exact}

Event_Log :: struct {
	outcomes: [2 * appmodel.MAX_ACTIONS]appmodel.Outcome,
	count: int,
	held: appshell.Event,
	defer_outcome: bool,
	replay: Replay,
	replayed: u64,
	click: appshell.Target,
}
events: Event_Log // main thread only

screen_event :: proc(state: rawptr, view: ^appshell.View, event: appshell.Event) -> bool {
	if event.kind == .Click {events.click = event.target}
	if event.kind == .Outcome {
		if events.count == len(events.outcomes) {posix._exit(1)}
		events.outcomes[events.count] = event.outcome
		events.count += 1
		if events.defer_outcome && event.outcome.code != appmodel.CODE_UNSUPPORTED {
			events.defer_outcome = false
			events.held = event
			return true
		}
	}
	if event.kind == .Shown && events.replay != .None && events.held.kind == .Outcome {
		// Route variations of an actual hub outcome through the public Screen
		// event consumer. Every real click still goes through shell input.
		old := events.held
		route := events.replay
		events.replay = .None
		switch route {
		case .Ticket: old.outcome.ticket += 1
		case .Key: old.outcome.key += 1
		case .Section: old.outcome.section += 1
		case .Selection: old.outcome.selection.selection_generation += 1
		case .Exact, .None:
		}
		events.replayed = old.outcome.ticket
		redraw := topics.SCREEN.event(state, view, old)
		return topics.SCREEN.event(state, view, event) || redraw
	}
	return topics.SCREEN.event(state, view, event)
}

desktop_stamp :: proc(_: rawptr) -> appmodel.Desktop_Stamp {
	generation := sync.atomic_load_explicit(&fixture.selection_generation, .Acquire)
	stamp := appmodel.Desktop_Stamp{owner = {0 = 1}, root = {1, 2}, selection_generation = generation}
	name := "default" if generation % 2 == 1 else "other"
	stamp.profile_n = u8(copy(stamp.profile[:], name))
	return stamp
}

Desk_State :: struct {
	home: string,
	open, selected: u64,
	request: window.Resident_Request,
	status: int,
}

menu :: proc(user: rawptr, spec: status_item.Spec) {
	desk := (^Desk_State)(user)
	for group in spec.sections {
		for row in group.rows {
			if row.title == "Open Noko" {desk.open = row.id}
		}
	}
}

desk_attach :: proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {
	menu(user, spec)
	return {slot = 1, lifetime = 1}, true
}

desk_update :: proc(user: rawptr, _: status_item.Handle, spec: status_item.Spec) -> bool {
	menu(user, spec)
	return true
}

desk_poll :: proc(user: rawptr, _: status_item.Handle) -> (u64, bool) {
	desk := (^Desk_State)(user)
	selected := desk.selected
	desk.selected = 0
	return selected, selected != 0
}

desk_run :: proc(user: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request,
	data: rawptr) -> window.Result {
	desk := (^Desk_State)(user)
	desk.selected = desk.open
	desk.request = turn({phase = .Idle}, data)
	if desk.request.action != .Open {return {failure = .Init_Rejected}}
	desk.request.hooks.visibility(nil, desk.request.user, .Visible)
	desk.status = drive((^appshell.Shell)(data), desk)
	desk.request.hooks.visibility(nil, desk.request.user, .Hidden)
	_ = turn({phase = .Ended}, data)
	return {}
}

pump :: proc(_: rawptr, _: int) -> bool {return true}
desk_detach :: proc(_: rawptr, _: status_item.Handle) {}

main :: proc() {os.exit(run(os.args[1:]))}

run :: proc(args: []string) -> int {
	if len(args) != 2 || (args[1] != "normal" && args[1] != "held" && args[1] != "disabled" && args[1] != "desktop") {return 2}
	home := string(posix.getenv("HOME"))
	if kit.check_home(home, args[0], context.temp_allocator) != .None {return 2}
	xdg := string(posix.getenv("XDG_CONFIG_HOME"))
	if xdg != "" && xdg != fmt.tprintf("%s/config", home) {return 2}
	a := context.allocator
	fixture.backing, fixture.hold_next = a, args[1] == "held"
	local: ^topics.Local_Work
	if args[1] != "disabled" {
		local = topics.local_work_open(xdg, a, {notify = observe_result, entry = observe_entry})
		if local == nil {return 1}
	}
	defer topics.local_work_free(local)
	screen := topics.SCREEN
	screen.source.open = source_open
	screen.source.act = source_act
	screen.source.read = source_read
	screen.event = screen_event
	screens := [1]appshell.Screen{screen}
	sources: [appshell.MAX_SCREENS]appmodel.Source
	listed, fits := appshell.screen_sources(screens[:], &sources)
	if !fits {return 1}
	// lifetime: the hub borrows this offscreen Desktop observer until join.
	runtime := appmodel.Desktop_Runtime{observe = desktop_stamp}
	if args[1] == "desktop" {sync.atomic_store_explicit(&fixture.selection_generation, 1, .Release)}
	h, made := appmodel.hub_create({home = home, local_work = local,
		desktop = &runtime if args[1] == "desktop" else nil}, listed, a)
	if !made {return 1}
	defer appmodel.hub_destroy(h)
	desk := Desk_State{home = home, status = 1}
	sh, created := appshell.shell_create(screens[:], h, {
		user = &desk, attach = desk_attach, update = desk_update, poll = desk_poll,
		pump = pump, detach = desk_detach, run = desk_run, config = {width = WIDTH, height = HEIGHT},
	}, a)
	if !created {return 1}
	defer appshell.shell_destroy(sh)
	supervisor, opened, _ := appservice.open_reported(-1, appservice.DEFAULT_TIMING, a)
	if !opened {return 1}
	appmodel.hub_set_visible(h, true)
	status := 1
	if appservice.spawn(supervisor, appmodel.hub_service(h)) == .None {
		if appshell.shell_run(sh).failure == .None {status = desk.status}
	}
	_ = appmodel.hub_stop(h)
	sync.sema_post(&fixture.release)
	sync.sema_post(&fixture.release_entry)
	joined, released := appservice.shutdown_reported(supervisor, 20_000)
	if !joined {posix._exit(1)}
	if !released {return 1}
	fmt.println("joined")
	return status
}

read_line :: proc(buffer: []u8) -> (string, bool) {
	for i in 0..<len(buffer) {
		n := posix.read(0, &buffer[i], 1)
		for n < 0 && posix.errno() == .EINTR {n = posix.read(0, &buffer[i], 1)}
		if n != 1 {return "", false}
		if buffer[i] == '\n' {return string(buffer[:i]), true}
	}
	return "", false
}

Target :: struct {
	kind: u8,
	key: u64,
	box: ui.Rect,
}

Label :: struct {
	text: string,
	x, y: f64,
	clip: ui.Rect,
}

Frame :: struct {
	width, height: int,
	labels: []Label,
	targets: []Target,
	outcomes: []appmodel.Outcome,
	click: appshell.Target,
	pixels, body_pixels, revision, acted, failures, prompt, probe, replayed: u64,
	open, ready, busy, failed, presented: bool,
	result: string,
	entries, next_entries, waiting, results, allocations, draft_failures, presentations: int,
}

pixel_digest :: proc(px: ^paint.Pixels, left, top: int) -> u64 {
	digest: u64 = 14695981039346656037
	for y in top..<px.height {
		for byte in px.data[y * px.stride + left * 4:y * px.stride + px.width * 4] {
			digest = (digest ~ u64(byte)) * 1099511628211
		}
	}
	return digest
}

frame :: proc(sh: ^appshell.Shell, width, height: int, probe: u64) -> bool {
	px, error := appshell.shell_capture(sh, f64(width), f64(height), 1)
	if error != .None {return false}
	defer paint.release(&px)
	if px.width != width || px.height != height || px.stride < width * 4 ||
	   len(px.data) < px.stride * height {return false}
	labels: [appshell.MAX_LABELS]Label
	for l, i in sh.frame.labels[:sh.frame.label_count] {
		labels[i] = {l.text, l.baseline.x, l.baseline.y, l.clip}
	}
	targets: [appshell.MAX_QUADS]Target
	count := 0
	for command in ui.window_commands(&sh.scene) {
		if command.kind != .Target {continue}
		r := command.rect
		if ui.window_pick(&sh.scene, {r.left + r.width / 2, r.top + r.height / 2}).id != command.id {continue}
		if count == len(targets) {return false}
		id := u64(command.id)
		targets[count] = {u8(id >> 56), id & appshell.MAX_TARGET_KEY, r}
		count += 1
	}
	f := Frame{
		width = width, height = height, labels = labels[:sh.frame.label_count], targets = targets[:count],
		outcomes = events.outcomes[:events.count], click = events.click, probe = probe, replayed = events.replayed,
		pixels = pixel_digest(&px, 0, 0), body_pixels = pixel_digest(&px, 200, 94),
		revision = appmodel.model_revision(&sh.model, topics.SCREEN.source.id),
		presented = appshell.view_presented(&appshell.View{
			shell = sh, section = sh.active, selection = sh.selection, generation = sh.generation,
		}),
		entries = sync.atomic_load_explicit(&fixture.entries, .Acquire),
		next_entries = sync.atomic_load_explicit(&fixture.next_entries, .Acquire),
		results = sync.atomic_load_explicit(&fixture.results, .Acquire),
		waiting = sync.atomic_load_explicit(&fixture.waiting, .Acquire),
		allocations = sync.atomic_load_explicit(&fixture.allocations, .Acquire),
		draft_failures = sync.atomic_load_explicit(&fixture.draft_failures, .Acquire),
		presentations = sync.atomic_load_explicit(&fixture.presentations, .Acquire),
	}
	if health, ok := appmodel.model_health(&sh.model, topics.SCREEN.source.id); ok {
		f.acted, f.failures, f.failed = health.acted, health.failures, health.failed
	}
	if data, ok := appmodel.model_data(&sh.model, topics.SCREEN.source.id, topics.Data); ok {
		f.open, f.ready, f.busy, f.prompt = data.work.open, data.work.ready, data.work.busy, data.work.prompt.key
		f.result = fmt.tprintf("%v", data.work.result)
	}
	ok := kit.emit(f, context.temp_allocator)
	events.count = 0
	events.replayed = 0
	events.click = {}
	return ok
}

switch_profile :: proc(home, name: string) -> bool {
	if name != "default" && name != "other" {return false}
	observation: profiles.Observed
	profiles.observe(home, &observation)
	if observation.state == .Absent {
		if profiles.bootstrap(home, &observation) != .None {return false}
		profiles.observe(home, &observation)
	}
	if observation.state != .Ready {return false}
	buffer: [4096]u8
	root, located := profiles.root(home, buffer[:])
	if !located {return false}
	next: lc.Catalog
	current := &observation.catalog
	active := profiles.active_name(&observation)
	if active == name {return true}
	if _, found := lc.catalog_find(current, name); !found {
		if lc.catalog_change(root, {op = .Create, expected_revision = current.revision, expected_profile = active, name = name}, &next) != .None {
			return false
		}
		observation.catalog = next
	}
	return lc.catalog_change(root, {op = .Switch, expected_revision = current.revision,
		expected_profile = profiles.active_name(&observation), name = name}, &next) == .None
}

dimensions :: proc(arg: string) -> (width, height: int) {
	switch arg {
	case "wide": return WIDTH, HEIGHT
	case "narrow": return 720, HEIGHT
	case "short": return WIDTH, 380
	}
	return 0, 0
}

drive :: proc(sh: ^appshell.Shell, desk: ^Desk_State) -> int {
	fmt.println("ready")
	h := sh.model.hub
	width, height := WIDTH, HEIGHT
	for _ in 0..<4096 {
		free_all(context.temp_allocator)
		buffer: [128]u8
		line, ok := read_line(buffer[:])
		if !ok {return 1}
		verb, _, arg := strings.partition(line, " ")
		probe: u64
		switch verb {
		case "quit": return 0
		case "tick": _ = appshell.shell_turn({phase = .Live}, sh)
		case "frame":
		case "refresh": appmodel.hub_refresh(h)
		case "resize":
			width, height = dimensions(arg)
			if width == 0 {return 2}
		case "click", "double":
			xs, sep, ys := strings.partition(arg, " ")
			x, x_ok := strconv.parse_f64(xs)
			y, y_ok := strconv.parse_f64(ys)
			if sep == "" || !x_ok || !y_ok {return 2}
			for _ in 0..<(2 if verb == "double" else 1) {
				appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
				appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
			}
		case "escape", "return":
			_ = appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_ESCAPE if verb == "escape" else window.KEY_RETURN})
		case "scroll":
			appshell.shell_scroll(sh, {x = 600, y = 280, dy = -180, precise = true})
		case "hide":
			desk.request.hooks.visibility(nil, desk.request.user, .Hidden)
			desk.request.hooks.visibility(nil, desk.request.user, .Visible)
			appmodel.hub_refresh(h)
		case "profile", "selection":
			if !switch_profile(desk.home, arg) {return 1}
			// The no-runtime case leaves the queued Allow for the source to
			// fence. In the Desktop case the shell also observes selection.
			if verb == "selection" {
				if appmodel.hub_env(h).desktop == nil {return 2}
				sync.atomic_add_explicit(&fixture.selection_generation, 1, .Acq_Rel)
				_ = appshell.shell_turn({phase = .Live}, sh)
			}
		case "fill":
			sync.atomic_store_explicit(&fixture.gate, .After_Fill, .Release)
			for i in 1..=appmodel.MAX_ACTIONS {
				ticket, posted := appmodel.hub_post(h, 0, FILL, u64(i))
				if !posted {return 1}
				probe = ticket
			}
			if !sync.sema_wait_with_timeout(&fixture.blocked, WAIT) {return 1}
		case "probe":
			ticket, posted := appmodel.hub_post(h, 0, FILL, 0)
			if !posted {return 1}
			probe = ticket
		case "fail-job": sync.atomic_store_explicit(&fixture.arm_job_failure, true, .Release)
		case "fail-draft":
			sync.atomic_store_explicit(&fixture.fail_draft, true, .Release)
			appmodel.hub_refresh(h)
		case "hold-act": sync.atomic_store_explicit(&fixture.gate, .Before_Act, .Release)
		case "hold-read": sync.atomic_store_explicit(&fixture.gate, .After_Act, .Release)
		case "barrier":
			sync.atomic_store_explicit(&fixture.gate, .Before_Read, .Release)
			appmodel.hub_refresh(h)
			if !sync.sema_wait_with_timeout(&fixture.blocked, WAIT) {return 1}
		case "held":
			if !sync.sema_wait_with_timeout(&fixture.blocked, WAIT) {return 1}
		case "release": sync.sema_post(&fixture.release)
		case "release-entry": sync.sema_post(&fixture.release_entry)
		case "stop": _ = appmodel.hub_stop(h)
		case "code":
			n, parsed := strconv.parse_int(arg)
			if !parsed || n < 0 || n > 255 {return 2}
			sync.atomic_store_explicit(&fixture.next_code, n + 1, .Release)
		case "defer-outcome": events.defer_outcome = true
		case "outcome":
			if events.held.kind != .Outcome {return 2}
			switch arg {
			case "ticket": events.replay = .Ticket
			case "key": events.replay = .Key
			case "section": events.replay = .Section
			case "selection": events.replay = .Selection
			case "exact": events.replay = .Exact
			case: return 2
			}
			// Dimensions change forces a fresh Shown from the renderer.
			width = (WIDTH - 1) if width == WIDTH else WIDTH
		case "stale":
			key, parsed := strconv.parse_u64(arg)
			if !parsed || key == 0 {return 2}
			ticket, posted := appmodel.hub_post(h, 0, ALLOW_VERB, key)
			if !posted {return 1}
			probe = ticket
		case:
			return 2
		}
		if !frame(sh, width, height, probe) {
			fmt.eprintfln("could not capture %s", verb)
			return 1
		}
	}
	return 1
}
