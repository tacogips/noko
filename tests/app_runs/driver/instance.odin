#+build darwin
package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:sys/posix"
import "core:time"

import appmodel "../../../odin/appmodel"
import runs_screen "../../../odin/appscreens/runs"
import timeline_screen "../../../odin/appscreens/timeline"
import appshell "../../../odin/appshell"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"
import kit "../../app_shell/kit"

Instance_Case :: struct {
	session, revision: u64,
	profile, identity, scope: string,
	birth, birth_instance, definition, plan_instance: [32]u8,
	root_mismatch: bool,
	// A stale Open must leave the preceding frame's selection in place.
	stale: bool,
	step, cause, problem: string,
	output: string,
	lines: []string,
}

Instance_Journey :: struct {
	stamp: appmodel.Desktop_Stamp,
	pin: appmodel.Desktop_Pin,
	cases: []Instance_Case,
}

instance_timeline :: proc(home, scratch: string) -> int {
	memory := context.temp_allocator
	file, err := os.read_entire_file(fmt.tprintf("%s/observation.json", scratch), memory)
	journey: Instance_Journey
	if err != nil || json.unmarshal(file, &journey.cases, allocator = memory) != nil {return fail("observation fixture")}
	dir := fmt.ctprintf("%s/.noko/nokoapp/instances", home)
	st: posix.stat_t
	if posix.lstat(dir, &st) != .OK {return fail("instance folder")}
	journey.pin = {u64(u32(st.st_dev)), u64(st.st_ino)}
	journey.stamp = {owner = {0 = 1}, root = journey.pin, profile_n = 7, selection_generation = 1}
	copy(journey.stamp.profile[:], "default")
	// lifetime: session_run joins before this fixture and its stamp leave scope.
	runtime := appmodel.Desktop_Runtime{
		owner = &journey,
		observe = proc(user: rawptr) -> appmodel.Desktop_Stamp {return (^Instance_Journey)(user).stamp},
	}
	sources := [?]appmodel.Source{runs_screen.SCREEN.source, timeline_screen.SCREEN.source}
	code, _ := kit.session_run(kit.production(), LIVE, {home = home, desktop = &runtime}, sources[:], instance_journey, &journey)
	return code
}

observation_frame :: proc(sh: ^appshell.Shell) -> bool {
	pixels, err := appshell.shell_capture(sh, 1380, 840, 1)
	paint.release(&pixels)
	return err == .None
}

observation_click :: proc(sh: ^appshell.Shell, text: string) -> bool {
	if !observation_frame(sh) {return false}
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.text != text {continue}
		for command in ui.window_commands(&sh.scene) {
			if command.kind != .Target {continue}
			p := [2]f32{f32(label.baseline.x + 1), f32(label.baseline.y - 1)}
			if !ui.rect_contains(command.rect, p) {continue}
			x, y := f64(p.x), f64(p.y)
			appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
			appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
			return true
		}
	}
	return false
}

observation_label :: proc(sh: ^appshell.Shell, text: string) -> bool {
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.text == text {return true}
	}
	return false
}

observation_wait :: proc(sh: ^appshell.Shell, ref: appmodel.Run_Reference, acted: u64, attempt: u64, problem: string) -> (^timeline_screen.Data, bool) {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		data, has := appmodel.model_data(&sh.model, timeline_screen.ID, timeline_screen.Data)
		health, ready := appmodel.model_health(&sh.model, timeline_screen.ID)
		if ready && health.acted > acted {
			if problem != "" {
				return nil, health.failed && appmodel.problem_text(&health.problem) == problem
			}
			if has && data.output_ticket > acted && data.attempt == attempt && !health.failed {
				switch r in ref {
				case appmodel.Default_Run:
					if data.run == r.number && data.instance.session == 0 {return data, true}
				case appmodel.Instance_Run:
					if data.run == r.session && data.instance == r {return data, true}
				}
			}
		}
		time.sleep(10 * time.Millisecond)
	}
	health, ready := appmodel.model_health(&sh.model, timeline_screen.ID)
	fmt.eprintfln("Timeline timeout: ready=%v acted=%d after=%d failed=%v problem=%s",
	               ready, health.acted, acted, health.failed, appmodel.problem_text(&health.problem))
	if data, has := appmodel.model_data(&sh.model, timeline_screen.ID, timeline_screen.Data); has {
		fmt.eprintfln("Timeline selection: run=%d instance=%d ticket=%d attempt=%d expected=%d",
		               data.run, data.instance.session, data.output_ticket, data.attempt, attempt)
	}
	return nil, false
}

observation_target :: proc(j: ^Instance_Journey, c: Instance_Case) -> (appmodel.Run_Reference, bool) {
	if c.profile == "" {return appmodel.Default_Run{c.session}, true}
	profile, profile_ok := appmodel.desktop_text(c.profile)
	identity, identity_ok := appmodel.desktop_text(c.identity)
	pin := j.pin
	if c.root_mismatch {pin.inode = 1 if pin.inode != 1 else 2}
	scope := appmodel.Desktop_Scope.Project if c.scope == "project" else .User
	ref := appmodel.Instance_Run{session = c.session, binding = {
		root = pin, profile = profile, identity = identity, scope = scope, selected = true,
		revision = c.revision, selection_revision = c.revision,
		birth = {c.birth, c.birth_instance}, digests = {c.definition, c.plan_instance},
	}}
	return ref, profile_ok && identity_ok
}

instance_journey :: proc(app: ^kit.Session, user: rawptr) -> int {
	j := (^Instance_Journey)(user)
	screens := [?]appshell.Screen{runs_screen.SCREEN, timeline_screen.SCREEN}
	desk := appshell.Desk{pump = proc(user: rawptr, wait_ms: int) -> bool {return true}}
	sh, made := appshell.shell_create(screens[:], app.hub, desk, context.allocator)
	if !made {return fail("create offscreen Timeline")}
	defer appshell.shell_destroy(sh)

	appshell.shell_key(sh, {kind = .Down, key_code = window.KEY_2, modifiers = {.Command}})
	if sh.active != TIMELINE {return fail("select Timeline")}
	v := appshell.View{shell = sh, section = TIMELINE, theme = &sh.theme, selection = sh.selection}
	acted: u64
	prior_step: string
	for c, i in j.cases {
		ref, valid := observation_target(j, c)
		if !valid {return fail("observation reference")}
		stamp := j.stamp
		if c.stale {stamp.selection_generation += 1}
		_ = appshell.shell_turn({phase = .Live}, sh)
		if health, ok := appmodel.model_health(&sh.model, timeline_screen.ID); ok {acted = health.acted}
		event := timeline_screen.open_event(ref, stamp)
		changed := timeline_screen.SCREEN.event(sh.states[TIMELINE], &v, event)
		sh.dirty = true
		if c.stale || (c.profile != "" && c.profile != "default") {
			if changed || !observation_frame(sh) || !observation_label(sh, prior_step) {
				return fail(fmt.tprintf("case %d: stale or foreign Open changed the frame", i))
			}
			continue
		}
		data, settled := observation_wait(sh, ref, acted, 0, c.problem)
		if !settled || !observation_frame(sh) {return fail(fmt.tprintf("case %d: observation did not settle", i))}
		if c.problem != "" {
			if !observation_label(sh, c.problem) || (prior_step != "" && observation_label(sh, prior_step)) {
				return fail(fmt.tprintf("case %d: a failed Open showed prior steps", i))
			}
			continue
		}
		if !data.recorded || fmt.tprintf("%v", data.ending) != c.cause || !observation_label(sh, c.step) {
			return fail(fmt.tprintf("case %d: wrong journal or frame", i))
		}
		acted = data.output_ticket
		attempt: u64
		for row in data.attempts {
			if int(row.ticket.step) < len(data.steps) && data.steps[row.ticket.step] == c.step {
				attempt = row.attempt
				break
			}
		}
		if attempt == 0 || !observation_click(sh, c.step) {return fail("click attempt")}
		selected, observed := observation_wait(sh, ref, acted, attempt, "")
		output := c.output if c.output != "" else "Not_Stored"
		if !observed || fmt.tprintf("%v", selected.output) != output || len(selected.lines) != len(c.lines) {
			return fail(fmt.tprintf("case %d: wrong attempt output", i))
		}
		for line, index in c.lines {
			if selected.lines[index] != line {return fail(fmt.tprintf("case %d: wrong output text", i))}
		}
		prior_step = c.step
	}
	if !kit.emit(struct{cases: int}{len(j.cases)}, context.temp_allocator) {return 1}
	return 0
}
