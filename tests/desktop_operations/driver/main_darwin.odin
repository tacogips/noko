#+build darwin
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import appservice "../../../odin/appservice"
import appshell "../../../odin/appshell"
import operations "../../../odin/appscreens/operations"
import instances "../../../odin/appscreens/instances"
import runs "../../../odin/appscreens/runs"
import timeline "../../../odin/appscreens/timeline"
import settings "../../../odin/appscreens/settings"
import flows "../../../odin/appscreens/flows"
import topics "../../../odin/appscreens/topics"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import status_item "../../../vendor/emaki/odin/gekko/status_item"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../../app_shell/kit"

WAIT :: 12 * time.Second
WIDTH :: 1380
HEIGHT :: 1190

main :: proc() {
	os.exit(run(os.args[1:]))
}

fail :: proc(why: string) -> int {
	fmt.eprintfln("desktop operations driver: %s", why)
	return 1
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return fail("expected MODE SCRATCH")}
	home := string(posix.getenv("HOME"))
	if !strings.has_suffix(home, "/home") || kit.check_home(home, args[1], context.temp_allocator) != .None {return fail("private HOME refused")}
	switch args[0] {
	case "before_reload", "operation_once", "reopen", "damaged", "dismiss_on_close", "dismiss_on_hide":
		return screen_run(args[0], home, args[1])
	case:
		return probe_run(args[0], home)
	}
}

// The fixture supplies only a windowless Desk. Sources, buttons, input,
// snapshots and painting are the production composition.
SCREENS := [?]appshell.Screen{runs.SCREEN, timeline.SCREEN, operations.SCREEN, instances.SCREEN,
	settings.SCREEN, flows.SCREEN, topics.SCREEN}

Desk_Fixture :: struct {
	mode, scratch: string,
	menu_open, menu_quit, queued: u64,
	ok: bool,
}

menu_ids :: proc(f: ^Desk_Fixture, spec: status_item.Spec) {
	for section in spec.sections {
		for row in section.rows {
			switch row.title {
			case "Open Noko": f.menu_open = row.id
			case "Quit Noko": f.menu_quit = row.id
			}
		}
	}
}

desk_attach :: proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {
	menu_ids((^Desk_Fixture)(user), spec)
	return {slot = 1, lifetime = 1}, true
}

desk_update :: proc(user: rawptr, h: status_item.Handle, spec: status_item.Spec) -> bool {
	menu_ids((^Desk_Fixture)(user), spec)
	return true
}

desk_poll :: proc(user: rawptr, h: status_item.Handle) -> (u64, bool) {
	f := (^Desk_Fixture)(user)
	id := f.queued
	f.queued = 0
	return id, id != 0
}

nap :: proc(user: rawptr, wait_ms: int) -> bool {return true}
desk_detach :: proc(user: rawptr, h: status_item.Handle) {}

screen_run :: proc(mode, home, scratch: string) -> int {
	sources: [len(SCREENS)]appmodel.Source
	for screen, i in SCREENS {sources[i] = screen.source}
	a := context.allocator
	sup, ok := appservice.open(-1, appservice.DEFAULT_TIMING, a)
	if !ok {return fail("supervisor")}
	hub, made := appmodel.hub_create({home = home}, sources[:], a)
	if !made {
		_, _ = appservice.shutdown_reported(sup, 3000)
		return fail("hub")
	}
	fixture := Desk_Fixture{mode = mode, scratch = scratch}
	desk := appshell.Desk{user = &fixture, attach = desk_attach, update = desk_update, poll = desk_poll,
		pump = nap, detach = desk_detach, run = desk_run, config = {title = "Noko", width = WIDTH, height = HEIGHT}}
	shell, created := appshell.shell_create(SCREENS[:], hub, desk, a)
	if created {
		if appservice.spawn(sup, appmodel.hub_service(hub)) == .None {
			result := appshell.shell_run(shell)
			fixture.ok = fixture.ok && result.failure == .None
		}
	}
	_ = appmodel.hub_stop(hub)
	joined, released := appservice.shutdown_reported(sup, 3000)
	if !joined {return fail("feed join")}
	if created {appshell.shell_destroy(shell)}
	appmodel.hub_destroy(hub)
	if !fixture.ok || !released {return fail("screen journey")}
	return 0
}

capture :: proc(sh: ^appshell.Shell) -> bool {
	pixels, why := appshell.shell_capture(sh, WIDTH, HEIGHT, 1)
	if why != .None {
		fmt.eprintfln("desktop operations driver: capture failed: %v", why)
		return false
	}
	defer paint.release(&pixels)
	return len(pixels.data) > 0 && sh.frame.label_count > 0
}

label :: proc(sh: ^appshell.Shell, text: string) -> bool {
	for line in sh.frame.labels[:sh.frame.label_count] {
		if strings.has_prefix(line.text, text) {return true}
	}
	return false
}

wait_label :: proc(sh: ^appshell.Shell, text: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if sh.dirty && !capture(sh) {return false}
		if !sh.dirty && sh.content_valid && label(sh, text) {return true}
		time.sleep(15 * time.Millisecond)
	}
	fmt.eprintfln("missing frame label %q", text)
	return false
}

control_point :: proc(sh: ^appshell.Shell, text: string) -> (f64, f64, bool) {
	for line in sh.frame.labels[:sh.frame.label_count] {
		if !strings.has_prefix(line.text, text) {continue}
		x, y := line.baseline.x + 4, line.baseline.y - 6
		if ui.window_pick(&sh.scene, {f32(x), f32(y)}).id == ui.NO_ID {continue}
		return x, y, true
	}
	fmt.eprintfln("missing frame control %q", text)
	return 0, 0, false
}

click :: proc(sh: ^appshell.Shell, text: string) -> bool {
	x, y, ok := control_point(sh, text)
	if !ok {return false}
	appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
	return true
}

Frame_Line :: struct {
	frame: string,
	labels: []string,
}

write_frame :: proc(sh: ^appshell.Shell, name: string) -> bool {
	text: [appshell.MAX_LABELS]string
	for entry, i in sh.frame.labels[:sh.frame.label_count] {
		if strings.contains(entry.text, "PRIVATE-OPERATIONS") {return false}
		text[i] = entry.text
	}
	return kit.emit(Frame_Line{name, text[:sh.frame.label_count]}, context.temp_allocator)
}

present :: proc(sh: ^appshell.Shell, pick: string) -> bool {
	// Wait for the Operations source to open before posting its first action.
	if !click(sh, "Operations") || !wait_label(sh, "Service log") || !click(sh, "Local operations") {return false}
	return wait_label(sh, pick) && click(sh, pick)
}

exists :: proc(path: string) -> bool {
	buf: [posix.PATH_MAX + 1]u8
	if len(path) >= len(buf) {return false}
	copy(buf[:], path)
	info: posix.stat_t
	return posix.lstat(cstring(&buf[0]), &info) == .OK
}

checkpoint :: proc(f: ^Desk_Fixture) -> bool {
	ready := fmt.tprintf("%s/page-ready", f.scratch)
	if os.write_entire_file_from_string(ready, "ready\n") != nil {return false}
	proceed := fmt.tprintf("%s/page-release", f.scratch)
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		if exists(proceed) {return true}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

open_offscreen :: proc(f: ^Desk_Fixture, mounted: ^window.Resident_Request,
	turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr,
) -> bool {
	f.queued = f.menu_open
	mounted^ = turn({phase = .Idle}, data)
	if mounted.action != .Open || mounted.user == nil {return false}
	// Invoke the shell side of init, since the paint adapter needs a native
	// window and renderer. This also restores the visible feed cadence.
	host := (^paint.Host)(mounted.user)
	return host.on_init != nil && host.on_init(host, nil)
}

close_offscreen :: proc(mounted: ^window.Resident_Request,
	turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr,
) -> bool {
	host := (^paint.Host)(mounted.user)
	if mounted.action != .Open || host == nil || host.on_close == nil {return false}
	host.on_close(host, nil, .Native_Closed)
	mounted^ = {}
	return turn({phase = .Ended}, data).action == .Wait
}

reconnect_frame :: proc(sh: ^appshell.Shell) -> bool {
	// Painting the waiting view sends Shown. Operations posts its reconnect
	// action from that callback and invalidates input until the action is read.
	return sh.dirty && !sh.content_valid && capture(sh) &&
		label(sh, "Waiting for a fresh local view") && !label(sh, "After ") &&
		!label(sh, "Confirm Run") && sh.dirty && !sh.content_valid
}

preview :: proc(sh: ^appshell.Shell) -> bool {
	return wait_label(sh, "Run selected local instance") && click(sh, "Run selected local instance") &&
		wait_label(sh, "Confirm local run") && label(sh, "Instance revision 1 · proposed session 1")
}

screen_journey :: proc(f: ^Desk_Fixture, sh: ^appshell.Shell, mounted: ^window.Resident_Request,
	turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr,
) -> bool {
	if !present(sh, "user / nightly") {return false}
	switch f.mode {
	case "before_reload":
		return wait_label(sh, "Reload this instance") && !label(sh, "Run selected local instance") &&
			write_frame(sh, "before_reload")
	case "dismiss_on_close", "dismiss_on_hide":
		if !preview(sh) || !write_frame(sh, "preview") {return false}
		x, y, found := control_point(sh, "Confirm Run")
		if !found {return false}
		mounted.hooks.pointer(nil, mounted.user, {kind = .Down, x = x, y = y})
		if sh.pressed == ui.NO_ID {return false}
		if f.mode == "dismiss_on_close" {
			if !close_offscreen(mounted, turn, data) || !open_offscreen(f, mounted, turn, data) {return false}
		} else {
			mounted.hooks.visibility(nil, mounted.user, .Hidden)
			mounted.hooks.visibility(nil, mounted.user, .Visible)
		}
		if !reconnect_frame(sh) {return false}
		// An old Confirm press cannot be completed on the new presentation.
		mounted.hooks.pointer(nil, mounted.user, {kind = .Up, x = x, y = y})
		if !wait_label(sh, "Run selected local instance") ||
		   label(sh, "Confirm Run") || label(sh, "Run 1 ·") || !write_frame(sh, "dismissed") {return false}
		// Reconnecting requires a fresh preview. Escape follows the same safe
		// dismissal contract as Return, leaving the session available.
		return preview(sh) && appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_ESCAPE}) &&
			wait_label(sh, "Run selected local instance") && !label(sh, "Confirm Run") &&
			!label(sh, "Run 1 ·") && write_frame(sh, "escaped")
	case "reopen", "damaged":
		if !wait_label(sh, "Run 1 · completed") || !click(sh, "Run 1 · completed") {return false}
		if f.mode == "damaged" {
			return wait_label(sh, "Run events unavailable or stale") && !label(sh, "After ") && write_frame(sh, "damaged")
		}
		return wait_label(sh, "After 0") && write_frame(sh, "reopen") &&
			click(sh, "Choose page") && wait_label(sh, "Page 2 · after 33") &&
			click(sh, "Page 2 · after 33") && wait_label(sh, "After 33") && write_frame(sh, "reopen_seek")
	}
	if !preview(sh) ||
	   !label(sh, "Quitting the app requests cancellation") || !write_frame(sh, "confirmation") {return false}
	if !appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_RETURN}) ||
	   !wait_label(sh, "Run selected local instance") || label(sh, "Run 1 ·") {
		fmt.eprintln("desktop operations driver: Return did not cancel the confirmation")
		return false
	}
	if !preview(sh) || !click(sh, "Confirm Run") || sh.content_valid || !sh.dirty {return false}
	// Closing the presentation immediately after confirmation must keep the
	// queued request and its owner alive.
	if !close_offscreen(mounted, turn, data) || !open_offscreen(f, mounted, turn, data) ||
	   !reconnect_frame(sh) {
		fmt.eprintln("desktop operations driver: first presentation did not reconnect after confirmation")
		return false
	}
	if !wait_label(sh, "After 0") || !label(sh, "Run 1 · completed") || !write_frame(sh, "page_0") {return false}
	if !checkpoint(f) || !wait_label(sh, "After 0") || !click(sh, "Next") || !wait_label(sh, "After 33") || !write_frame(sh, "page_33") {return false}

	// Use the shell's visibility and close callbacks supplied to the Desk.
	// The offscreen capture and model are the same live shell, with no window.
	mounted.hooks.visibility(nil, mounted.user, .Hidden)
	if !reconnect_frame(sh) || !close_offscreen(mounted, turn, data) ||
	   !open_offscreen(f, mounted, turn, data) || !reconnect_frame(sh) ||
	   !wait_label(sh, "After 33") || !write_frame(sh, "reconnected") {return false}
	if !click(sh, "Next") || !wait_label(sh, "After 65") || !write_frame(sh, "page_65") {return false}
	if !click(sh, "Next") || !wait_label(sh, "End of run events.") || !write_frame(sh, "empty") {return false}
	return click(sh, "First") && wait_label(sh, "After 0") && write_frame(sh, "first_again")
}

desk_run :: proc(user: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr) -> window.Result {
	f := (^Desk_Fixture)(user)
	sh := (^appshell.Shell)(data)
	if f.menu_open == 0 || f.menu_quit == 0 {return {}}
	mounted: window.Resident_Request
	f.ok = open_offscreen(f, &mounted, turn, data) && capture(sh) && sh.content_valid &&
		screen_journey(f, sh, &mounted, turn, data)
	if mounted.action == .Open {
		f.ok = close_offscreen(&mounted, turn, data) && f.ok
	}
	f.queued = f.menu_quit
	f.ok = turn({phase = .Idle}, data).action == .Quit && f.ok
	return {}
}
