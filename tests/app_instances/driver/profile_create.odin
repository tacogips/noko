#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:sync"
import "core:os"
import "core:time"

import appmodel "../../../odin/appmodel"
import appservice "../../../odin/appservice"
import screenprofiles "../../../odin/appscreens/profiles"
import settings_screen "../../../odin/appscreens/settings"
import appshell "../../../odin/appshell"
import lc "../../../odin/localconfig"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import kit "../../app_shell/kit"

profile_capture :: proc(sh: ^appshell.Shell) -> bool {
	pixels, err := appshell.shell_capture(sh, 1000, 740, 1)
	if err != .None {return false}
	paint.release(&pixels)
	return true
}

// Find a labeled target in the actual frame. Labels alone cannot be clicked.
profile_click :: proc(sh: ^appshell.Shell, title: string) -> bool {
	if !profile_capture(sh) {return false}
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.text != title {continue}
		for command in ui.window_commands(&sh.scene) {
			if command.kind != .Target {continue}
			r := command.rect
			if f32(label.baseline.x) < r.left || f32(label.baseline.x) >= r.left + r.width ||
			   f32(label.baseline.y) <= r.top || f32(label.baseline.y) > r.top + r.height {continue}
			x, y := f64(r.left + r.width / 2), f64(r.top + r.height / 2)
			appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
			appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
			return true
		}
	}
	return false
}

profile_wait :: proc(sh: ^appshell.Shell, ready: proc(^settings_screen.Data) -> bool) -> (^settings_screen.Data, bool) {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if data, ok := appmodel.model_data(&sh.model, settings_screen.SCREEN.source.id, settings_screen.Data); ok && ready(data) {
			return data, true
		}
		time.sleep(10 * time.Millisecond)
	}
	return nil, false
}

// Only the main thread accesses this capture of the shell's delivered outcome.
profile_outcome: appmodel.Outcome

// The source worker records the exact input and then forwards it to Settings.
profile_action_lock: sync.Mutex
profile_action: appmodel.Action

profile_forward_action :: proc(state: rawptr, action: appmodel.Action, stop: ^appservice.Signal) -> u8 {
	sync.mutex_lock(&profile_action_lock)
	profile_action = action
	sync.mutex_unlock(&profile_action_lock)
	return settings_screen.SCREEN.source.act(state, action, stop)
}

profile_shell :: proc(s: ^kit.Session) -> (^appshell.Shell, bool) {
	screen := settings_screen.SCREEN
	screen.event = proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
		if e.kind == .Outcome {profile_outcome = e.outcome}
		return settings_screen.SCREEN.event(state, v, e)
	}
	screens := [?]appshell.Screen{screen}
	desk := appshell.Desk{pump = proc(user: rawptr, wait_ms: int) -> bool {return true}}
	return appshell.shell_create(screens[:], s.hub, desk, context.allocator)
}

profile_wait_outcome :: proc(sh: ^appshell.Shell, before: u64) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if profile_outcome.ticket > before {return true}
		time.sleep(10 * time.Millisecond)
	}
	return false
}

profile_name_input :: proc(sh: ^appshell.Shell, name: string) -> bool {
	for i in 0 ..< len(name) {
		if !profile_click(sh, name[i:i+1]) {return false}
	}
	return true
}

profile_submit :: proc(sh: ^appshell.Shell, name: string) -> bool {
	before := profile_outcome.ticket
	data, ok := appmodel.model_data(&sh.model, settings_screen.SCREEN.source.id, settings_screen.Data)
	if !ok {return false}
	key := data.stamp << 12
	if !profile_click(sh, "Review") || !profile_click(sh, "Yes, create") || !profile_wait_outcome(sh, before) {return false}
	sync.mutex_lock(&profile_action_lock)
	action := profile_action
	sync.mutex_unlock(&profile_action_lock)
	return action.ticket == profile_outcome.ticket && action.key == key && profile_outcome.key == key &&
	       action.section == profile_outcome.section && action.value_n == u8(len(name)) &&
	       string(action.value[:action.value_n]) == name
}

Creation_Line :: struct {
	step, active, name: string,
	catalog: i64,
	generation, settings: u64,
	color: string,
	runs, artifacts: string,
}

profile_emit :: proc(step: string, d: ^settings_screen.Data) -> bool {
	part := &d.profiles
	if part.state != .Ready || !part.has_settings {return false}
	active := lc.name_string(&part.names[part.active])
	for i in 0 ..< part.count {
		line := Creation_Line{step = step, active = active, name = lc.name_string(&part.names[i]),
			catalog = part.catalog_revision, generation = part.generations[i], color = "Unset"}
		if i == part.active {
			line.settings, line.color = part.settings_revision, reflect.enum_string(part.color)
			line.runs, line.artifacts = lc.leaf_string(&part.runs.leaf), lc.leaf_string(&part.artifacts.leaf)
		}
		if !emit(line) {return false}
	}
	return true
}

profile_home_empty :: proc(home: string) -> bool {
	handle, err := os.open(home)
	if err != nil {return false}
	entries, read_error := os.read_dir(handle, -1, context.temp_allocator)
	close_error := os.close(handle)
	return read_error == nil && close_error == nil && len(entries) == 0
}

// Sweep the serializer for exactly the record type used by the journey. A
// failed build must reach neither the writer nor the caller's next step.
profile_records :: proc() -> int {
	Capture :: struct {
		bytes: [512]u8,
		n:     int,
	}
	line := Creation_Line{"created", "default", "work", 1, 9, 1, "Unset", "runs", "artifacts"}
	for limit in 0 ..< 128 {
		// json.marshal resets temporary memory when using another allocator.
		// Keep the bounded record storage outside that reset.
		buffer: [4096]u8
		arena: mem.Arena
		mem.arena_init(&arena, buffer[:])
		refusal := kit.Refusing{left = limit, backing = mem.arena_allocator(&arena)}
		memory := kit.live_memory()
		memory.write = kit.refusing(&refusal)
		capture: Capture
		memory.out = {ctx = &capture, write = proc(ctx: rawptr, data: []u8) -> (int, bool) {
			sink := (^Capture)(ctx)
			if len(data) > len(sink.bytes) - sink.n {return 0, false}
			sink.n += copy(sink.bytes[sink.n:], data)
			return len(data), true
		}}
		written := kit.emit_step(line, memory)
		if written {
			if limit == 0 || capture.n == 0 || capture.bytes[capture.n - 1] != '\n' {return fail("incomplete creation record")}
			if !kit.write_record(kit.stdout_writer(), capture.bytes[:capture.n - 1]) {return 1}
			return 0
		}
		if capture.n != 0 {return fail("allocation refusal wrote a partial creation record")}
	}
	return fail("creation record never reached the writer")
}

profile_journey :: proc(s: ^kit.Session, user: rawptr) -> int {
	home := (^string)(user)^
	sh, made := profile_shell(s)
	if !made {return fail("no Settings shell")}
	defer appshell.shell_destroy(sh)
	_, ok := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {return d.profiles.state == .Absent})
	if !ok {return fail("no Absent Settings snapshot")}
	if !profile_click(sh, "New") {return fail("Settings is missing a drawn New target")}
	if !profile_home_empty(home) || !profile_name_input(sh, "work") || !profile_click(sh, "Review") ||
	   !profile_home_empty(home) || !profile_click(sh, "Cancel") || !profile_home_empty(home) {
		return fail("opening, editing or cancelling create did not stay inert")
	}
	if !profile_click(sh, "New") || !profile_name_input(sh, "work") || !profile_submit(sh, "work") {
		return fail("could not submit Settings create")
	}
	if profile_outcome.code == appmodel.CODE_UNSUPPORTED {return fail("Settings create outcome was unsupported")}
	if profile_outcome.code != u8(settings_screen.Code.Done) {return fail("Settings create failed")}
	d, created := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {
		return d.profiles.count == 2 && d.creation.ticket == profile_outcome.ticket && d.creation.match
	})
	if !created || !profile_emit("created", d) {return fail("could not observe the created profile")}
	if !profile_click(sh, "work") || !profile_click(sh, "Use this profile") {return fail("could not select work")}
	picked, selected := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {return active_is(d, "work")})
	if !selected || !profile_emit("selected", picked) {return fail("could not observe work in use")}
	if !profile_click(sh, "Dark") {return fail("could not set Dark")}
	dark, changed := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {return d.profiles.color == .Dark})
	if !changed || !profile_emit("dark", dark) {return fail("could not observe Dark")}
	return 0
}

profile_reopen :: proc(s: ^kit.Session, user: rawptr) -> int {
	sh, made := profile_shell(s)
	if !made {return fail("no reopened Settings shell")}
	defer appshell.shell_destroy(sh)
	d, ready := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {return active_is(d, "work")})
	if !ready || !profile_emit("reopened", d) {return fail("could not read reopened Settings")}
	return 0
}

profile_ready_create :: proc(s: ^kit.Session, user: rawptr) -> int {
	sh, made := profile_shell(s)
	if !made {return fail("no Ready Settings shell")}
	defer appshell.shell_destroy(sh)
	_, ready := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {return active_is(d, "work")})
	if !ready || !profile_click(sh, "New") || !profile_name_input(sh, "next") || !profile_submit(sh, "next") {
		return fail("could not submit Ready creation")
	}
	if profile_outcome.code != u8(settings_screen.Code.Done) {return fail("Ready creation failed")}
	d, created := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {
		return d.profiles.count == 3 && d.creation.ticket == profile_outcome.ticket && d.creation.match
	})
	if !created || !profile_emit("ready-create", d) {return fail("could not observe Ready creation")}
	return 0
}

profile_fault :: proc(s: ^kit.Session, user: rawptr) -> int {
	when !lc.FAULTS {return fail("requires LOCALCONFIG_FAULTS")}
	sh, made := profile_shell(s)
	if !made {return fail("no fault-test Settings shell")}
	defer appshell.shell_destroy(sh)
	_, ready := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {return active_is(d, "work")})
	if !ready || !profile_click(sh, "New") || !profile_name_input(sh, "fault") {return fail("no fault draft")}
	fault := (^lc.Catalog_Fault)(user)^
	when lc.FAULTS {lc.inject_catalog_fault(fault)}
	if !profile_submit(sh, "fault") {return fail("could not submit fault-test creation")}
	need := settings_screen.Code.Failed if fault == .Rename else settings_screen.Code.Uncertain
	if profile_outcome.code != u8(need) {return fail("wrong fault-test outcome")}
	if need == .Uncertain {
		if _, observed := profile_wait(sh, proc(d: ^settings_screen.Data) -> bool {
			return d.creation.ticket == profile_outcome.ticket && !d.creation.match
		}); !observed {return fail("uncertain creation did not reach readback")}
	}
	if !emit(Code_Line{action = "create", code = fmt.tprintf("%v", need)}) {return 1}
	return 0
}

profile_read :: proc(home: string) -> int {
	buf: [1024]u8
	root, located := screenprofiles.root(home, buf[:])
	if !located {return fail("no profiles path")}
	catalog, err := new(lc.Catalog, context.allocator)
	if err != nil {return fail("no catalog memory")}
	defer free(catalog, context.allocator)
	if lc.catalog_observe(root, catalog) != .None {return fail("no independent catalog")}
	for &member in catalog.members[:catalog.count] {
		name := lc.name_string(&member.name)
		loc, found := lc.catalog_locator(root, name)
		if found != .None {return fail("no independent locator")}
		settings, inspected := lc.inspect(&loc)
		if inspected != .None {return fail("no independent settings")}
		runs, _ := lc.effective(&settings, .Run_Store)
		artifacts, _ := lc.effective(&settings, .Artifact_Root)
		if !emit(Creation_Line{"read", lc.name_string(&catalog.active), name, catalog.revision,
			member.generation, settings.revision, reflect.enum_string(settings.color), runs, artifacts}) {return 1}
	}
	return 0
}

profile_mode :: proc(home, mode: string) -> int {
	body: proc(^kit.Session, rawptr) -> int
	user: rawptr
	fault: lc.Catalog_Fault
	borrowed_home := home
	switch mode {
	case "profile_bootstrap_reopen":
		body, user = profile_journey, &borrowed_home
	case "profile_reopen": body = profile_reopen
	case "profile_ready_create": body = profile_ready_create
	case "profile_rename", "profile_sync":
		fault = .Rename if mode == "profile_rename" else .Dir_Sync
		body, user = profile_fault, &fault
	case: return fail("unknown profile mode")
	}
	source := settings_screen.SCREEN.source
	source.act = profile_forward_action
	code, end := session(home, LIVE, source, body, user)
	if end != .Stopped {return fail("Settings worker did not join")}
	return code
}
