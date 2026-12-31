#+build darwin
// Offscreen controller for the Topics journey. The Desk supplies only menu
// input and lifecycle. The production screen, feed, shell and painter do the work.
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
import appservice "../../../odin/appservice"
import "../../../odin/appscreens/topics/disclosure"
import runs "../../../odin/appscreens/runs"
import profiles "../../../odin/appscreens/profiles"
import topics "../../../odin/appscreens/topics"
import appshell "../../../odin/appshell"
import lc "../../../odin/localconfig"
import jobs "../../../odin/topicjobs"
import tp "../../../odin/topics"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import status_item "../../../vendor/emaki/odin/gekko/status_item"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../../app_shell/kit"

WIDTH :: 1380
HEIGHT :: 840
TOPICS :: 1

Driver :: struct {
	probe: bool,
	host: topics.Detail_Host,
	menu, open, refresh, quit: u64,
	request: window.Resident_Request,
	live: bool,
	code: int,
	profile_change: i64, // revision returned by the last profile command
}

Probe :: struct {
	hold, deny: bool, // atomic
	entered, resume: sync.Sema,
	failure: int, // atomic, allocation position plus one, or negative exact size
}

// A process-local test adapter. Installed only by the separate probe mode.
faults: Probe

allow :: proc(_: rawptr, _: tp.Key, _: disclosure.Tab, _: jobs.Kind) -> bool {
	if sync.atomic_exchange_explicit(&faults.hold, false, .Acq_Rel) {
		sync.sema_post(&faults.entered)
		if !sync.sema_wait_with_timeout(&faults.resume, 15 * time.Second) {return false}
	}
	return !sync.atomic_load_explicit(&faults.deny, .Acquire)
}

Allocation :: struct {
	backing: mem.Allocator,
	left: int,
}

deny_once :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int,
                 loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	d := (^Allocation)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if d.left < 0 {
			if size == -d.left {return nil, .Out_Of_Memory}
		} else {
			d.left -= 1
			if d.left == 0 {return nil, .Out_Of_Memory}
		}
	}
	return d.backing.procedure(d.backing.data, mode, size, alignment, old, old_size, loc)
}

probe_read :: proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft,
                   problem: ^appmodel.Problem) -> appmodel.Read_Status {
	at := sync.atomic_exchange_explicit(&faults.failure, 0, .Acq_Rel)
	if at == 0 {return topics.SCREEN.source.read(state, full, stop, draft, problem)}
	fault := Allocation{draft.allocator, at}
	draft.allocator = {deny_once, &fault}
	result := topics.SCREEN.source.read(state, full, stop, draft, problem)
	draft.allocator = fault.backing
	return result
}

menu_spec :: proc(d: ^Driver, spec: status_item.Spec) {
	for group in spec.sections {
		for row in group.rows {
			if !row.enabled {continue}
			switch row.title {
			case "Open Noko": d.open = row.id
			case "Refresh": d.refresh = row.id
			case "Quit Noko": d.quit = row.id
			}
		}
	}
}

desk :: proc(d: ^Driver) -> appshell.Desk {
	return {
		user = d,
		config = {title = "Topics test", width = WIDTH, height = HEIGHT},
		attach = proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {
			menu_spec((^Driver)(user), spec)
			return {slot = 1, lifetime = 1}, true
		},
		update = proc(user: rawptr, _: status_item.Handle, spec: status_item.Spec) -> bool {
			menu_spec((^Driver)(user), spec)
			return true
		},
		detach = proc(_: rawptr, _: status_item.Handle) {},
		pump = proc(_: rawptr, _: int) -> bool {return true},
		poll = proc(user: rawptr, _: status_item.Handle) -> (u64, bool) {
			d := (^Driver)(user)
			id := d.menu
			d.menu = 0
			return id, id != 0
		},
		run = script,
	}
}

Target :: struct {
	kind: u8,
	key: u64,
	x, y: f64,
}

Frame :: struct {
	labels: []string,
	targets: []Target,
	revision, acted, failures: u64,
	active: int,
	pixels: u64,
	profile_name: string,
	profile_revision, profile_change: i64,
}

emit_frame :: proc(d: ^Driver, sh: ^appshell.Shell, want_pixels: bool) -> bool {
	pixels, err := appshell.shell_capture(sh, WIDTH, HEIGHT, 1)
	if err != .None {return false}
	defer paint.release(&pixels)
	digest: u64
	if want_pixels {
		digest = 14695981039346656037
		// Below the tabs and navigation, inside the detail content clip.
		for y in 235..<775 {
			start := y * pixels.stride + 520 * 4
			end := y * pixels.stride + 1370 * 4
			for byte in pixels.data[start:end] {digest = (digest ~ u64(byte)) * 1099511628211}
		}
	}
	labels, le := make([]string, sh.frame.label_count, context.temp_allocator)
	targets, te := make([dynamic]Target, context.temp_allocator)
	if le != nil || te != nil {return false}
	for i in 0..<len(labels) {labels[i] = sh.frame.labels[i].text}
	for command in ui.window_commands(&sh.scene) {
		if command.kind != .Target {continue}
		id := u64(command.id)
		x, y := command.rect.left + command.rect.width / 2, command.rect.top + command.rect.height / 2
		if ui.window_pick(&sh.scene, {x, y}).id != command.id {continue}
		n, append_err := append(&targets, Target{u8(id >> 56), id & appshell.MAX_TARGET_KEY, f64(x), f64(y)})
		if n != 1 || append_err != nil {return false}
	}
	health, _ := appmodel.model_health(&sh.model, topics.SCREEN.source.id)
	if health == nil {return false}
	frame := Frame{
		labels = labels, targets = targets[:], active = sh.active, pixels = digest,
		revision = appmodel.model_revision(&sh.model, topics.SCREEN.source.id),
		acted = health.acted, failures = health.failures,
	}
	if d.probe && sh.active == TOPICS {
		// Report the profile from the snapshot used for this frame. Reading the
		// catalog again here would acknowledge before the screen sees the change.
		if data, ok := appmodel.model_data(&sh.model, topics.SCREEN.source.id, topics.Data); ok && data.profile.known {
			frame.profile_name = strings.trim_right(string(data.profile.name[:]), "\x00")
			frame.profile_revision = data.profile.revision
		}
		frame.profile_change = d.profile_change
	}
	return kit.emit(frame, context.temp_allocator)
}

read_line :: proc(buffer: []u8) -> (string, bool) {
	start := time.tick_now()
	fd := posix.pollfd{fd = 0, events = {.IN}}
	for i in 0..<len(buffer) {
		n: int
		for {
			left := 60 * time.Second - time.tick_since(start)
			if left <= 0 {return "", false}
			fd.revents = {}
			ready := posix.poll(&fd, 1, i32(max(1, left / time.Millisecond)))
			if ready < 0 && posix.errno() == .EINTR {continue}
			if ready <= 0 || .IN not_in fd.revents {return "", false}
			n = int(posix.read(0, &buffer[i], 1))
			if n < 0 && posix.errno() == .EINTR {continue}
			break
		}
		if n != 1 {return "", false}
		if buffer[i] == '\n' {return string(buffer[:i]), true}
	}
	return "", false
}

control :: proc(d: ^Driver, sh: ^appshell.Shell, verb, arg: string) -> bool {
	switch verb {
	case "click":
		x_text, split, y_text := strings.partition(arg, " ")
		x, x_ok := strconv.parse_f64(x_text)
		y, y_ok := strconv.parse_f64(y_text)
		if split == "" || !x_ok || !y_ok {return false}
		appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
		appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
	case "scroll":
		dy, ok := strconv.parse_f64(arg)
		if !ok {return false}
		appshell.shell_scroll(sh, {x = 650, y = 420, dy = dy, precise = true})
	case "refresh": d.menu = d.refresh
	case "close":
		d.request.hooks.visibility(nil, d.request.user, .Hidden)
		d.live = false
		_ = appshell.shell_turn({phase = .Ended}, sh)
	case "open":
		if d.live {return false}
		d.menu = d.open
		d.request = appshell.shell_turn({phase = .Idle}, sh)
		d.live = d.request.action == .Open
		if !d.live {return false}
		d.request.hooks.visibility(nil, d.request.user, .Visible)
	case "frame", "pixels":
	case:
		return d.probe && inject(d, sh, verb, arg)
	}
	return true
}

inject :: proc(d: ^Driver, sh: ^appshell.Shell, verb, arg: string) -> bool {
	switch verb {
	case "hold": sync.atomic_store_explicit(&faults.hold, true, .Release)
	case "held": return sync.sema_wait_with_timeout(&faults.entered, 7 * time.Second)
	case "release": sync.sema_post(&faults.resume)
	case "deny": sync.atomic_store_explicit(&faults.deny, true, .Release)
	case "allow": sync.atomic_store_explicit(&faults.deny, false, .Release)
	case "fail":
		n, ok := strconv.parse_int(arg)
		if !ok || n < 0 || n > 4096 {return false}
		sync.atomic_store_explicit(&faults.failure, n + 1, .Release)
	case "fail-row":
		sync.atomic_store_explicit(&faults.failure, -len("Last retained history entry"), .Release)
	case "profile":
		revision, ok := switch_profile(sh.model.hub.env.home, arg)
		if !ok {return false}
		d.profile_change = revision
	case "fill":
		// Only a probe uses unsupported actions to fill real outcome capacity.
		for i in 0..<appmodel.MAX_ACTIONS {
			_, posted := appmodel.hub_post(sh.model.hub, TOPICS, appmodel.CODE_UNSUPPORTED, u64(i))
			if !posted {break}
		}
	case: return false
	}
	return true
}

// A probe uses the same native profile owner as Settings. It never changes
// the HOME-based topic store.
switch_profile :: proc(home, name: string) -> (i64, bool) {
	if name != "default" && name != "other" {return 0, false}
	observation: profiles.Observed
	profiles.observe(home, &observation)
	if observation.state == .Absent {
		if profiles.bootstrap(home, &observation) != .None {return 0, false}
		profiles.observe(home, &observation)
	}
	if observation.state != .Ready {return 0, false}
	buffer: [4096]u8
	root, located := profiles.root(home, buffer[:])
	if !located {return 0, false}
	next: lc.Catalog
	active := profiles.active_name(&observation)
	current := &observation.catalog
	_, found := lc.catalog_find(current, name)
	if !found {
		if lc.catalog_change(root, {op = .Create, expected_revision = current.revision, expected_profile = active, name = name}, &next) != .None {
			return 0, false
		}
		observation.catalog = next
	} else if active == name {return current.revision, true}
	if lc.catalog_change(root, {op = .Switch, expected_revision = current.revision,
		expected_profile = profiles.active_name(&observation), name = name}, &next) != .None {
		return 0, false
	}
	return next.revision, true
}

script :: proc(user: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr) -> window.Result {
	d, sh := (^Driver)(user), (^appshell.Shell)(data)
	if d.open == 0 || d.refresh == 0 || d.quit == 0 {return {failure = .Init_Rejected}}
	d.menu = d.open
	d.request = turn({phase = .Idle}, sh)
	d.live = d.request.action == .Open
	if !d.live || !emit_frame(d, sh, false) {return {failure = .Init_Rejected}}
	for {
		free_all(context.temp_allocator)
		buffer: [128]u8
		line, ok := read_line(buffer[:])
		if !ok {break}
		if line == "quit" {
			d.menu = d.quit
			if d.live {
				close := turn({phase = .Live}, sh)
				if close.action != .Quit {break}
				d.request.hooks.visibility(nil, d.request.user, .Hidden)
				_ = turn({phase = .Ended}, sh)
				d.live = false
				return {}
			}
			request := turn({phase = .Idle}, sh)
			if request.action == .Quit {return {}}
			break
		}
		verb, _, arg := strings.partition(line, " ")
		if !control(d, sh, verb, arg) {
			fmt.eprintln("Topics controller command failed:", verb)
			break
		}
		// A click is routed against the presented frame from the preceding
		// reply. The turn then takes the feed and applies real outcomes.
		if d.live {_ = turn({phase = .Live}, sh)}
		if !emit_frame(d, sh, verb == "pixels") {break}
	}
	fmt.eprintln("Topics controller failed to complete the Desk lifecycle")
	d.code = 1
	return {failure = .Init_Rejected}
}

run :: proc(args: []string) -> int {
	if len(args) != 2 || (args[1] != "journey" && args[1] != "probe") {return 2}
	home := string(posix.getenv("HOME"))
	if kit.check_home(home, args[0], context.temp_allocator) != .None {return 2}
	// lifetime: retain the controller and mailbox if shutdown fails to join.
	d, err := new(Driver, context.allocator)
	if err != nil {return 1}
	retained := false
	defer {if !retained {free(d, context.allocator)}}
	d.probe = args[1] == "probe"
	screens := [?]appshell.Screen{runs.SCREEN, topics.SCREEN}
	if d.probe {
		d.host.allows = allow
		screens[TOPICS].source.read = probe_read
	}
	sources: [appshell.MAX_SCREENS]appmodel.Source
	listed, fits := appshell.screen_sources(screens[:], &sources)
	if !fits {return 1}
	hub, ok := appmodel.hub_create({home = home, topic_disclosure = &d.host}, listed, context.allocator)
	if !ok {return 1}
	sh, created := appshell.shell_create(screens[:], hub, desk(d), context.allocator)
	if !created {
		appmodel.hub_destroy(hub)
		return 1
	}
	supervisor, opened := appservice.open(-1, appservice.DEFAULT_TIMING, context.allocator)
	if !opened {
		appshell.shell_destroy(sh)
		appmodel.hub_destroy(hub)
		return 1
	}
	appmodel.hub_set_visible(hub, true)
	started := appservice.spawn(supervisor, appmodel.hub_service(hub)) == .None
	result := window.Result{failure = .Init_Rejected}
	if started {result = appshell.shell_run(sh)}
	// Release any held probe before joining, even after a malformed command.
	sync.sema_post(&faults.resume)
	_ = appmodel.hub_stop(hub)
	joined, released := appservice.shutdown_reported(supervisor, 3000)
	if !joined {retained = true; return 1}
	appshell.shell_destroy(sh)
	appmodel.hub_destroy(hub)
	if result.failure != .None || d.code != 0 || !released {return 1}
	return 0 if kit.emit(struct { joined: bool }{true}, context.temp_allocator) else 1
}

main :: proc() {os.exit(run(os.args[1:]))}
