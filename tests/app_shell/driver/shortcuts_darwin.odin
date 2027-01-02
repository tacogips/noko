#+build darwin
package main

import "base:intrinsics"
import "core:mem"
import NS "core:sys/darwin/Foundation"

import appmodel "../../../odin/appmodel"
import appservice "../../../odin/appservice"
import appshell "../../../odin/appshell"
import status_item "../../../vendor/emaki/odin/gekko/status_item"
import ev "../../../vendor/emaki/odin/gekko/tests/command_keys/events"
import window "../../../vendor/emaki/odin/gekko/window"
import AK "vendor:darwin/AppKit"
import kit "../kit"

foreign import shortcuts_libc "system:System"
foreign shortcuts_libc {
	pthread_main_np :: proc "c" () -> i32 ---
}

Shortcut_Case :: struct {
	name:    string,
	key:     window.Key,
	command: string, // empty represents a nil answer
	redraw:  bool,
}

Shortcut_Line :: struct {
	name:                      string,
	used, quit, close:         bool,
	active, asks, changed_key: int,
	asked:                     u64,
	keys, hidden, refreshed:   [2]int,
	refresh:                   [2]bool,
}

Shortcut_State :: struct {
	case_data: Shortcut_Case,
	line:      Shortcut_Line,
}

// Borrowed until the current case's autorelease pool drains.
shortcut_string :: proc(s: string) -> ^NS.String {
	o := NS.String.alloc()->initWithBytes(raw_data(s), NS.UInteger(len(s)), NS.UTF8StringEncoding)
	return intrinsics.objc_send(^NS.String, o, "autorelease")
}

shortcut_run :: proc(
	user: rawptr,
	turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request,
	data: rawptr,
) -> window.Result {
	state := (^Shortcut_State)(user)
	sh := (^appshell.Shell)(data)
	request := turn({phase = .Idle}, data)
	if request.action != .Open {return {failure = .Init_Rejected}}
	defer {_ = turn({phase = .Ended}, data)}
	if request.hooks.key == nil || request.user == nil || sh.win != nil ||
	   sh.active != 0 || sh.intents.quit || sh.intents.close || sh.model.hub.refresh != {} {
		return {failure = .Init_Rejected}
	}

	NS.scoped_autoreleasepool()
	key := state.case_data.key
	// Gekko's modifier bits follow the AppKit bits starting at Caps Lock (16).
	key.flags = u64(transmute(u8)key.modifiers) << 16
	event_type: u64
	switch key.kind {
	case .Down: event_type = ev.DOWN
	case .Up: event_type = ev.UP
	case .Flags_Changed: event_type = 12
	}
	plain := shortcut_string("q" if state.case_data.command == "r" else "r")
	if plain == nil {return {failure = .Allocation}}
	answers := ev.Answers{type = event_type, flags = key.flags, code = key.key_code, plain = plain}
	if state.case_data.command != "" {
		answers.command = shortcut_string(state.case_data.command)
		if answers.command == nil {return {failure = .Allocation}}
	}
	// lifetime: answers and the pool's strings outlive this event and the hook call.
	native_event := ev.event(&answers)
	if native_event == nil {return {failure = .Allocation}}
	defer ev.dispose(native_event)
	key.event = (^AK.Event)(native_event)

	line := &state.line
	line.used = request.hooks.key(nil, request.user, key)
	line.asks, line.asked = answers.asks, answers.asked
	line.active, line.quit, line.close = sh.active, sh.intents.quit, sh.intents.close
	for i in 0 ..< len(line.refresh) {
		line.refresh[i] = i in sh.model.hub.refresh
	}
	return {}
}

shortcut_case :: proc(c: Shortcut_Case) -> bool {
	state := Shortcut_State{case_data = c, line = {name = c.name}}
	screen := appshell.Screen{
		title = "First",
		source = {
			id = "first", visible_ms = 100, hidden_ms = 100,
			open = proc(env: appmodel.Env, a: mem.Allocator) -> (rawptr, bool) {return nil, true},
			read = proc(state: rawptr, full: bool, stop: ^appservice.Signal, draft: ^appmodel.Draft, problem: ^appmodel.Problem) -> appmodel.Read_Status {
				return .Unchanged
			},
			close = proc(state: rawptr) {},
		},
		create = proc(a: mem.Allocator) -> (rawptr, bool) {return nil, true},
		destroy = proc(state: rawptr, a: mem.Allocator) {},
		build = proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {},
		event = proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
			s := (^Shortcut_State)(v.shell.desk.user)
			#partial switch e.kind {
			case .Hidden:
				s.line.hidden[v.section] += 1
			case .Key:
				s.line.keys[v.section] += 1
				key := s.case_data.key
				if e.key != key.key_code || e.modifiers != key.modifiers || e.repeat != key.is_repeat {
					s.line.changed_key += 1
				}
				return s.case_data.redraw
			}
			return false
		},
		refresh = proc(state: rawptr, v: ^appshell.View) {
			(^Shortcut_State)(v.shell.desk.user).line.refreshed[v.section] += 1
		},
	}
	screens := [2]appshell.Screen{screen, screen}
	screens[1].title, screens[1].source.id = "Second", "second"
	source_storage: [appshell.MAX_SCREENS]appmodel.Source
	sources, listed := appshell.screen_sources(screens[:], &source_storage)
	if !listed {return false}
	hub, made := appmodel.hub_create({}, sources, context.allocator)
	if !made {return false}
	defer appmodel.hub_destroy(hub)
	// lifetime: Desk.user borrows state until shell destruction. The desk is synchronous.
	desk := appshell.Desk{
		user = &state,
		attach = proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool) {return {}, true},
		detach = proc(user: rawptr, h: status_item.Handle) {},
		poll = proc(user: rawptr, h: status_item.Handle) -> (u64, bool) {return 0, false},
		pump = proc(user: rawptr, wait_ms: int) -> bool {return true},
		run = shortcut_run,
		config = {title = "Noko", width = 1380, height = 840},
	}
	sh, created := appshell.shell_create(screens[:], hub, desk, context.allocator)
	if !created {return false}
	defer appshell.shell_destroy(sh)
	result := appshell.shell_run(sh)
	return result.failure == .None && kit.emit(state.line, context.temp_allocator)
}

shortcuts :: proc() -> int {
	if pthread_main_np() != 1 {return fail("shortcuts require the main thread")}
	for c in ([]Shortcut_Case{
		{"Q/x", {key_code = window.KEY_Q, modifiers = {.Command}}, "x", false},
		{"Q/r", {key_code = window.KEY_Q, modifiers = {.Command}}, "r", false},
		{"R/w", {key_code = window.KEY_R, modifiers = {.Command}}, "w", false},
		{"A/shift-Q", {key_code = window.KEY_A, modifiers = {.Command, .Shift}}, "Q", false},
		{"Q/repeat-r", {key_code = window.KEY_Q, modifiers = {.Command, .Caps_Lock, .Function}, is_repeat = true}, "r", false},
		{"2/q", {key_code = window.KEY_2, modifiers = {.Command}}, "q", false},
		{"3/q", {key_code = window.KEY_3, modifiers = {.Command}}, "q", true},
		{"Q/up", {key_code = window.KEY_Q, modifiers = {.Command}, kind = .Up}, "q", false},
		{"Q/flags", {key_code = window.KEY_Q, modifiers = {.Command}, kind = .Flags_Changed}, "q", false},
		{"Q/plain", {key_code = window.KEY_Q}, "q", true},
		{"Q/control", {key_code = window.KEY_Q, modifiers = {.Command, .Control}}, "q", false},
		{"Q/option", {key_code = window.KEY_Q, modifiers = {.Command, .Option}, is_repeat = true}, "q", true},
		{"R/missing", {key_code = window.KEY_R, modifiers = {.Command}}, "", false},
		{"W/missing", {key_code = window.KEY_W, modifiers = {.Command}}, "", false},
		{"Q/missing", {key_code = window.KEY_Q, modifiers = {.Command}}, "", false},
		{"R/multiple", {key_code = window.KEY_R, modifiers = {.Command}}, "rr", false},
		{"W/multiple", {key_code = window.KEY_W, modifiers = {.Command}}, "ww", false},
		{"Q/multiple", {key_code = window.KEY_Q, modifiers = {.Command}}, "qq", false},
	}) {
		if !shortcut_case(c) {return fail(c.name)}
	}
	return 0
}
