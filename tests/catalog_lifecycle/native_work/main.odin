#+build darwin
package main

// Offscreen driver for the Local Work source registered by noko-app.
// Input selects a rendered target or waits for a published state.
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import topics "../../../odin/appscreens/topics"
import appservice "../../../odin/appservice"
import appshell "../../../odin/appshell"
import workhost "../../../odin/workhost"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import kit "../../app_shell/kit"

STATE_WAIT_LIMIT :: 42 * time.Second
WORK_OPEN_TARGET :: u8(16)

Trace :: struct {
	hold: bool,
	release: sync.Sema,
}

entry :: proc(data: rawptr, value: workhost.Task_Run_Entry) {
	trace := (^Trace)(data)
	fmt.printfln("entry %s %s %s %d", value.step, value.attempt, value.session, value.ordinal)
	if trace != nil && trace.hold && value.step == "next" && !sync.sema_wait_with_timeout(&trace.release, 16 * time.Second) {
		fmt.println("hold timed out")
		posix._exit(1)
	}
}

notice :: proc(_: rawptr, task, point: string) {
	switch point {
	case "writer-busy", "local-work-waiting", "local-work-result":
		fmt.printfln("%s %s", point, task)
	}
}

pump :: proc(_: rawptr, _: int) -> bool {return true}

main :: proc() {
	os.exit(run(os.args[1:]))
}

run :: proc(args: []string) -> int {
	if len(args) != 2 {return 2}
	home := string(posix.getenv("HOME"))
	if kit.check_home(home, args[0], context.temp_allocator) != .None {return 2}
	if args[1] == "credentials" || args[1] == "late-owner" {
		fmt.println("ready")
		return custody_control(home, args[1])
	}
	if args[1] != "normal" && args[1] != "held" && args[1] != "disabled" {return 2}
	trace := Trace{hold = args[1] == "held"}
	a := context.allocator
	local: ^topics.Local_Work
	if args[1] != "disabled" {
		// lifetime: trace is borrowed by the source until shutdown joins it.
		local = topics.local_work_open(string(posix.getenv("XDG_CONFIG_HOME")), a, {data = &trace, notify = notice, entry = entry})
		if local == nil {return 1}
	}
	defer topics.local_work_free(local)
	screens := [?]appshell.Screen{topics.SCREEN}
	sources: [appshell.MAX_SCREENS]appmodel.Source
	listed, fits := appshell.screen_sources(screens[:], &sources)
	if !fits {return 1}
	hub, made := appmodel.hub_create({home = home, local_work = local}, listed, a)
	if !made {return 1}
	defer appmodel.hub_destroy(hub)
	sh, created := appshell.shell_create(screens[:], hub, {pump = pump, config = {width = 1380, height = 840}}, a)
	if !created {return 1}
	defer appshell.shell_destroy(sh)
	supervisor, opened, _ := appservice.open_reported(-1, appservice.DEFAULT_TIMING, a)
	if !opened {return 1}
	appmodel.hub_set_visible(hub, true)
	status := 1
	if appservice.spawn(supervisor, appmodel.hub_service(hub)) == .None {
		status = drive(sh, &trace)
	}
	_ = appmodel.hub_stop(hub)
	joined, released := appservice.shutdown_reported(supervisor, 20_000)
	if !joined {posix._exit(1)} // trace is still borrowed
	if !released {return 1}
	fmt.println("joined")
	return status
}

read_command :: proc(buffer: []u8) -> (string, bool) {
	for i in 0 ..< len(buffer) {
		n := posix.read(0, &buffer[i], 1)
		if n != 1 {return "", false}
		if buffer[i] == '\n' {return string(buffer[:i]), true}
	}
	return "", false
}

capture :: proc(sh: ^appshell.Shell) -> bool {
	_ = appshell.shell_turn({phase = .Live}, sh)
	if appshell.view_presented(&appshell.View{shell = sh}) {return true}
	pixels, failure := appshell.shell_capture(sh, 1380, 840, 1)
	if failure != .None {return false}
	paint.release(&pixels)
	return true
}

refresh_wait :: proc(sh: ^appshell.Shell) -> bool {
	start := time.tick_now()
	hub := sh.model.hub
	source := topics.SCREEN.source.id
	appmodel.hub_refresh(hub)
	// Topics refuses verb zero without an effect. The hub schedules a read
	// after the action and records its ticket in health, even on .Unchanged.
	// A pending snapshot or a read already in flight cannot meet this fence.
	ticket, posted := appmodel.hub_post(hub, 0, 0, 0)
	if !posted {return false}
	for time.tick_since(start) < STATE_WAIT_LIMIT {
		if !capture(sh) {return false}
		health, found := appmodel.model_health(&sh.model, source)
		if found && !health.failed && health.acted >= ticket &&
		   appmodel.model_revision(&sh.model, source) != 0 &&
		   appshell.view_presented(&appshell.View{shell = sh}) {return true}
	}
	fmt.eprintln("refresh timed out waiting for a presented Topics read")
	return false
}

// Kinds correspond to Topics' own target grammar. Coordinates always come
// from the frame. The test never guesses a task ID from a board row.
target :: proc(sh: ^appshell.Shell, kind: u8) -> (ui.Rect, u64, bool) {
	for command in ui.window_commands(&sh.scene) {
		if command.kind == .Target && u8(u64(command.id) >> 56) == kind {
			return command.rect, u64(command.id) & appshell.MAX_TARGET_KEY, true
		}
	}
	return {}, 0, false
}

click :: proc(sh: ^appshell.Shell, r: ui.Rect) {
	x, y := f64(r.left + r.width/2), f64(r.top + r.height/2)
	appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
	appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
}

open_timeout :: proc(sh: ^appshell.Shell, phase: string) {
	data, ok := appmodel.model_data(&sh.model, topics.SCREEN.source.id, topics.Data)
	presented := appshell.view_presented(&appshell.View{shell = sh})
	if !ok {
		fmt.eprintfln("%s timed out (no Topics data, presented=%v)", phase, presented)
		return
	}
	fmt.eprintfln("%s timed out (ready=%v open=%v busy=%v prompt=%v presented=%v result=%v)",
		phase, data.work.ready, data.work.open, data.work.busy, data.work.prompt.key != 0, presented, data.work.result)
}

button_wait :: proc(sh: ^appshell.Shell, kind: u8) -> (ui.Rect, u64, bool) {
	start := time.tick_now()
	for time.tick_since(start) < 12 * time.Second {
		if !capture(sh) {return {}, 0, false}
		if r, key, found := target(sh, kind); found {
			if kind != WORK_OPEN_TARGET {return r, key, true}
			// Back can publish a closed panel before the source releases the
			// cancelled job. Use the target from the settled, presented frame.
			data, ok := appmodel.model_data(&sh.model, topics.SCREEN.source.id, topics.Data)
			if ok && data.work.ready && !data.work.open && !data.work.busy && data.work.prompt.key == 0 &&
			   appshell.view_presented(&appshell.View{shell = sh}) {return r, key, true}
		}
		time.sleep(10 * time.Millisecond)
	}
	if kind == WORK_OPEN_TARGET {open_timeout(sh, "waiting for the Open target")}
	return {}, 0, false
}

state_wait :: proc(sh: ^appshell.Shell, desired: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < STATE_WAIT_LIMIT {
		if !capture(sh) {return false}
		data, ok := appmodel.model_data(&sh.model, topics.SCREEN.source.id, topics.Data)
		if ok {
			if desired == "disabled" && !data.work.ready {return true}
			if desired == "open" && data.work.open && !data.work.busy {return true}
			if desired == "closed" && data.work.ready && !data.work.open {return true}
			if desired == "waiting" {
				for row in data.work.rows {
					if row.question == "q" && row.question_text == "continue?" && row.source != "" {
						fmt.printfln("waiting %s %d %d", row.source, row.version, row.fence)
						return true
					}
				}
			}
			if desired == "complete" && !data.work.busy && data.work.result == .Completed {return true}
			if desired == "refused" && !data.work.busy && (data.work.result == .Refused ||
			   data.work.result == .Unconfirmed) {return true}
		}
		time.sleep(10 * time.Millisecond)
	}
	if desired == "open" {open_timeout(sh, "waiting for Work to open")}
	return false
}

drive :: proc(sh: ^appshell.Shell, trace: ^Trace) -> int {
	fmt.println("ready")
	prompt, previous, start_key: u64
	for _ in 0..<128 {
		buf: [64]u8
		command, ok := read_command(buf[:])
		if !ok {return 1}
		kind: u8
		switch command {
		case "quit": return 0
		case "release": sync.sema_post(&trace.release)
		case "refresh":
			if !refresh_wait(sh) {return 1}
		case "open": kind = WORK_OPEN_TARGET
		case "back": kind = 17
		case "start": kind = 21
		case "capture start":
			_, key, found := button_wait(sh, 21)
			if !found {return 1}
			start_key = key
		case "post start":
			if start_key == 0 {return 1}
			_, posted := appmodel.hub_post(sh.model.hub, 0, 21, start_key)
			if !posted {return 1}
		case "recover": kind = 22
		case "request": kind = 23
		case "allow": kind = 24
		case "cancel": kind = 25
		case "stale":
			// Replay the old click key at the real source through normal hub
			// admission. The next prompt must remain pending.
			if previous == 0 {return 1}
			_, posted := appmodel.hub_post(sh.model.hub, 0, 23, previous)
			if !posted {return 1}
		case "prompt":
			_, key, found := button_wait(sh, 24)
			if !found {return 1}
			data, available := appmodel.model_data(&sh.model, topics.SCREEN.source.id, topics.Data)
			if !available || data.work.prompt.key != key || data.work.prompt.next != "next" ||
			   len(data.work.prompt.suffix) != 1 || data.work.prompt.suffix[0] != "next" ||
			   data.work.prompt.task != "task-1" || data.work.prompt.store == {} ||
			   data.work.prompt.source == data.work.prompt.destination {return 1}
			previous, prompt = prompt, key
			fmt.printfln("proposal %d %s %s", key, data.work.prompt.source, data.work.prompt.destination)
		case:
			if strings.has_prefix(command, "wait ") {
				if !state_wait(sh, command[len("wait "):]) {return 1}
			} else if strings.has_prefix(command, "absent ") {
				name := command[len("absent "):]
				if !capture(sh) {return 1}
				absent: u8
				switch name {
				case "work": absent = WORK_OPEN_TARGET
				case "start": absent = 21
				case "request": absent = 23
				case "allow": absent = 24
				case: return 2
				}
				if _, _, found := target(sh, absent); found {return 1}
			} else {
				return 2
			}
		}
		if kind != 0 {
			r, _, found := button_wait(sh, kind)
			if !found {return 1}
			click(sh, r)
		}
		fmt.printfln("ok %s", command)
	}
	return 1
}
