#+build darwin
package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sys/posix"
import "core:time"
import app "../../../odin/appmodel"
import instances_screen "../../../odin/appscreens/instances"
import flows "../../../odin/appscreens/flows"
import profiles "../../../odin/appscreens/profiles"
import runs "../../../odin/appscreens/runs"
import settings "../../../odin/appscreens/settings"
import timeline "../../../odin/appscreens/timeline"
import approot "../../../odin/approot"
import shell "../../../odin/appshell"
import desktopapp "../../../odin/desktopapp"
import jobs "../../../odin/desktopjobs"
import execution "../../../odin/instanceexecution"
import rs "../../../odin/runstate"
import lc "../../../odin/localconfig"
import pv "../../../odin/providers"
import provider_store "../../../odin/providers/store"
import wh "../../../odin/workerhost"
import kit "../../app_shell/kit"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"

FIXTURE_PROVIDER :: "offline-fixture"
INSTANCE_SOURCE :: instances_screen.SCREEN.source.id

Prompt_Kind :: enum {Panel, Definition, Executable, Folder}

Desktop_Prompt :: struct {
	kind: Prompt_Kind,
	title, contains, answer: string,
}

Desktop_Fixture :: struct {
	case_name, scratch, model: string,
	start_catalog: u64,
	cut: string,
	prompts: [48]Desktop_Prompt,
	paths: [16][4096]u8,
	path_count: int,
	count, next: int,
	refuse_panel, refuse_stop_panel: int,
	bad: bool,
	outcome: app.Outcome,
}

desktop_configure_fixture :: proc(home, model: string) -> int {
	if !pv.valid_model(model) {return fail("invalid fixture model")}
	seen, err := new(profiles.Observed)
	if err != nil {return 1}
	defer free(seen)
	if profiles.bootstrap(home, seen) != .None {return fail("fixture profile could not be bootstrapped")}
	path: [approot.MAX_PATH]u8
	root, found := approot.locate(home, .Profiles, path[:])
	if !found {return 1}
	loc, located := lc.catalog_locator(root, lc.CATALOG_DEFAULT_PROFILE)
	if located != .None {return 1}
	snapshot, allocated := new(pv.Snapshot)
	if allocated != nil {return 1}
	defer free(snapshot)
	id, _ := pv.text_make(FIXTURE_PROVIDER)
	m, _ := pv.text_make(model)
	change := pv.Command{op = .Add, grant = {.Add}, id = id, driver = .Claude_Code,
		has_custom = true, custom = {count = 1, items = {0 = m}}}
	return 0 if provider_store.mutate(&loc, "local", &change, {}, snapshot) == .None else 1
}

desktop_prompt :: proc(f: ^Desktop_Fixture, kind: Prompt_Kind, title, text: string, a: mem.Allocator) -> (string, bool) {
	if f.next == f.count {f.bad = true; return "", false}
	p := f.prompts[f.next]
	f.next += 1
	if kind != p.kind || title != p.title || !strings.contains(text, p.contains) {
		fmt.eprintfln("unexpected Desk request %v %s at %d", kind, title, f.next)
		f.bad = true
		return "", false
	}
	if kind == .Panel && (f.next == f.refuse_panel || f.next == f.refuse_stop_panel) {return "", false}
	if kind == .Panel && title == "Configured agents and models" {
		return desktop_model_answer(f, p.answer, text, a)
	}
	answer, err := strings.clone(p.answer, a)
	return answer, err == nil
}

desktop_model_answer :: proc(f: ^Desktop_Fixture, prefix, text: string, a: mem.Allocator) -> (string, bool) {
	lines := text
	row := fmt.tprintf("  %s / %s · %s", FIXTURE_PROVIDER, pv.driver_id(.Claude_Code), f.model)
	ordinal := ""
	for line in strings.split_iterator(&lines, "\n") {
		if !strings.has_suffix(line, row) {continue}
		if ordinal != "" {f.bad = true; return "", false}
		ordinal = line[:len(line)-len(row)]
	}
	if ordinal == "" {f.bad = true; return "", false}
	answer, err := strings.concatenate({prefix, ordinal}, a)
	return answer, err == nil
}

desktop_screens :: proc() -> [5]shell.Screen {
	s := instances_screen.SCREEN
	s.event = proc(state: rawptr, v: ^shell.View, event: shell.Event) -> bool {
		if event.kind == .Outcome && event.outcome.desktop.key != {} {
			(^Desktop_Fixture)(v.shell.desk.user).outcome = event.outcome
		}
		return instances_screen.SCREEN.event(state, v, event)
	}
	workflows := flows.SCREEN
	workflows.event = proc(state: rawptr, v: ^shell.View, event: shell.Event) -> bool {
		if event.kind == .Outcome && event.outcome.desktop.key != {} {
			(^Desktop_Fixture)(v.shell.desk.user).outcome = event.outcome
		}
		return flows.SCREEN.event(state, v, event)
	}
	return {s, runs.SCREEN, timeline.SCREEN, settings.SCREEN, workflows}
}

desktop_case :: proc(home, scratch, mode, option: string) -> int {
	f := Desktop_Fixture{case_name = mode, scratch = scratch}
	if mode == "desktop-overlap" || mode == "desktop-catalog-stop" || mode == "desktop-running" {f.model = option}
	if mode == "desktop-cut" {f.cut = option}
	desktopapp.configure()
	screens := desktop_screens()
	hooks := jobs.Hooks{user = &f}
	if f.cut != "" {hooks.sync, hooks.ack = desktop_sync, desktop_ack}
	return kit.desktop_session_run(home, screens[:], LIVE, desktop_body, &f, hooks)
}

desktop_body :: proc(s: ^kit.Session, d: ^kit.Desktop_Session) -> int {
	f := (^Desktop_Fixture)(d.user)
	screens := desktop_screens()
	config := shell.native_desk().config
	config.activate = false
	desk := shell.Desk{
		user = f, config = config, pump = proc(_: rawptr, _: int) -> bool {return true},
		author_panel = proc(user: rawptr, p: shell.Author_Panel, a: mem.Allocator) -> (string, bool) {
			if p.title == "Stop this session" {
				return desktop_prompt((^Desktop_Fixture)(user), .Panel, p.title, p.message, a)
			}
			return desktop_prompt((^Desktop_Fixture)(user), .Panel, p.title, p.text, a)
		},
		choose_file = proc(user: rawptr, purpose: shell.File_Purpose, a: mem.Allocator) -> (string, bool) {
			return desktop_prompt((^Desktop_Fixture)(user), .Definition if purpose == .Definition else .Executable, "", "", a)
		},
		author_folder = proc(user: rawptr, a: mem.Allocator) -> (string, bool) {
			return desktop_prompt((^Desktop_Fixture)(user), .Folder, "", "", a)
		},
	}
	sh, created := shell.shell_create(screens[:], s.hub, desk, context.allocator)
	if !created {return fail("desktop runtime shell unavailable")}
	defer shell.shell_destroy(sh)
	if !desktopapp.bind(sh) {return fail("desktop instance adapters unavailable")}
	if f.case_name == "desktop-recover" {
		stamp := app.desktop_observe(&d.runtime)
		start := time.tick_now()
		for time.tick_since(start) < 10*time.Second {
			for row, i in jobs.snapshot(d.table, stamp) {
				if !row.orphan_exited {continue}
				return 0 if emit(struct {slot: int, blocked, orphan_exited, reaped: bool}{
					i, row.blocked, row.orphan_exited, row.reaped}) else 1
			}
			time.sleep(10*time.Millisecond)
		}
		return fail("no independently exited desktop child")
	}
	if f.case_name == "desktop-catalog-stop" {return desktop_catalog_stop(sh, d, f)}
	if !desktop_click(sh, "Nightly") {return fail("Nightly instance was not presented")}
	switch f.case_name {
	case "desktop-overlap":
		return desktop_overlap(sh, d, f)
	case "desktop-running":
		desktop_agent_review(f, "a", "Run", true)
		if !desktop_action(sh, f, "Run with agent", .Committed) ||
		   !desktop_action(sh, f, "Authorize launch once", .Pending) {return fail("running cut admission")}
		ticket := f.outcome.ticket
		row, started := desktop_fixture_start(d, f.outcome.desktop.key, 1, "a")
		if !started || f.bad || f.next != f.count {return fail("running cut did not dispatch")}
		if row.ticket != ticket {return fail("running cut dispatched a different ticket")}
		fmt.printf("dispatch %d\n", row.pid)
		start := time.tick_now()
		for time.tick_since(start) < 15*time.Second {
			if completed, ended := desktop_reaped(d, ticket, .Instance_Run); ended {
				return 0 if completed.outcome.state == .Completed else 1
			}
		}
		return fail("running cut timed out")
	case "desktop-reopen":
		if !desktop_click(sh, "Older") || !desktop_click(sh, "Older") ||
		   !desktop_action(sh, f, "Open Timeline", .Committed) || !desktop_timeline(sh, f.outcome.desktop.run, 1, .Cancelled) {
			return fail("restart lost the oldest exact Timeline")
		}
		return 0
	case "desktop-cut":
		if !desktop_action(sh, f, "Run", .Committed) ||
		   !desktop_action(sh, f, "Authorize launch once", .Pending) {return fail("cut fixture was not admitted")}
		// The controller owns the fault. Success requires observed reaping if
		// the child alone is killed and the elected owner remains alive.
		row, settled := desktop_reaped(d, f.outcome.ticket, .Instance_Run)
		if !settled {return fail("cut did not reach a bounded disposition")}
		return 0 if emit(struct {wait_status: i32, reaped, blocked: bool}{row.wait_status, row.reaped, row.blocked}) else 1
	}
	return fail("unknown desktop fixture mode")
}

desktop_click :: proc(sh: ^shell.Shell, label: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if desktop_hit(sh, label) {return true}
		time.sleep(10*time.Millisecond)
	}
	fmt.eprintfln("missing presented target %s", label)
	return false
}

desktop_hit :: proc(sh: ^shell.Shell, title: string) -> bool {
	pixels, err := shell.shell_capture(sh, sh.desk.config.width, sh.desk.config.height, 1)
	if err != .None {return false}
	paint.release(&pixels)
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.text != title {continue}
		for command in ui.window_commands(&sh.scene) {
			r := command.rect
			if command.kind != .Target || !ui.rect_contains(r, {f32(label.baseline.x), f32(label.baseline.y)}) {continue}
			point := ui.Point{r.left + r.width/2, r.top + r.height/2}
			if ui.window_pick(&sh.scene, point).id != command.id {continue}
			shell.shell_pointer(sh, {kind = .Down, x = f64(point.x), y = f64(point.y)})
			shell.shell_pointer(sh, {kind = .Up, x = f64(point.x), y = f64(point.y)})
			return true
		}
	}
	return false
}

desktop_action :: proc(sh: ^shell.Shell, f: ^Desktop_Fixture, label: string, want: app.Desktop_State) -> bool {
	ticket := f.outcome.ticket
	if !desktop_click(sh, label) {return false}
	return desktop_wait_action(sh, f, ticket, label, want)
}

desktop_wait_action :: proc(sh: ^shell.Shell, f: ^Desktop_Fixture, ticket: u64, label: string, want: app.Desktop_State) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if f.bad {return false}
		if f.outcome.ticket > ticket {
			fmt.printf("action %s %v\n", label, f.outcome.desktop.state)
			return f.outcome.desktop.state == want
		}
		time.sleep(10*time.Millisecond)
	}
	return false
}

desktop_reaped :: proc(d: ^kit.Desktop_Session, ticket: u64, mode: app.Desktop_Mode,
	timeout: time.Duration = 10*time.Second) -> (jobs.Observation, bool) {
	stamp := app.desktop_observe(&d.runtime)
	start := time.tick_now()
	for time.tick_since(start) < timeout {
		for row in jobs.snapshot(d.table, stamp) {
			if row.ticket == ticket && row.mode == mode && row.reaped && !row.busy {return row, true}
		}
		time.sleep(10*time.Millisecond)
	}
	return {}, false
}

desktop_add :: proc(f: ^Desktop_Fixture, p: Desktop_Prompt) {
	f.prompts[f.count] = p
	f.count += 1
}

desktop_agent_review :: proc(f: ^Desktop_Fixture, suffix, title: string, legacy: bool) {
	root := desktop_path(f, suffix, "")
	choice := "legacy " if legacy else ""
	desktop_add(f, {.Panel, "Configured agents and models", f.model, choice})
	desktop_add(f, {.Panel, "Agent workspace", "", ""})
	desktop_add(f, {.Folder, "", "", root})
	desktop_add(f, {.Executable, "", "", desktop_path(f, suffix, "/claude")})
	desktop_add(f, {.Panel, "Private agent home", "", ""})
	desktop_add(f, {.Folder, "", "", desktop_path(f, suffix, "/private")})
	desktop_add(f, {.Panel, title, f.model, ""})
}

desktop_overlap :: proc(sh: ^shell.Shell, d: ^kit.Desktop_Session, f: ^Desktop_Fixture) -> int {
	desktop_agent_review(f, "a", "Run", true)
	f.refuse_panel = f.count
	desktop_agent_review(f, "a", "Run", true)
	desktop_agent_review(f, "b", "Run concurrently", false)
	definition := desktop_path(f, "reload.json", "")
	desktop_add(f, {.Definition, "", "", definition})
	desktop_add(f, {.Definition, "", "", definition})
	desktop_agent_review(f, "c", "Run concurrently", false)
	desktop_add(f, {.Panel, "Stop this session", "Request stop for session 1?", ""})
	f.refuse_stop_panel = f.count
	desktop_add(f, {.Panel, "Stop this session", "Request stop for session 1?", ""})
	if !desktop_withhold(sh, d, f) {return fail("Settings did not retire the declined instance offer")}
	if !desktop_action(sh, f, "Run with agent", .Committed) {return fail("legacy instance preview refused")}
	legacy := jobs.offer_snapshot(d.table, app.desktop_observe(&d.runtime))
	if legacy.serial == 0 || legacy.source != INSTANCE_SOURCE || legacy.mode != .Instance_Run ||
	   !desktop_click(sh, "Settings") ||
	   !desktop_click(sh, "Start local workflow") {return fail("Settings did not consume the reviewed legacy launch")}
	a, first := desktop_fixture_start(d, legacy.key, 1, "a")
	if !first {return fail("session A never dispatched")}
	ar, _ := a.outcome.run.(app.Instance_Run)
	if !desktop_click(sh, "Instances") || !desktop_history(sh, 1, ar.binding.digests, running = true) {
		return fail("Instances did not publish running session A")
	}
	if !desktop_action(sh, f, "Run", .Busy) ||
	   !desktop_action(sh, f, "Run concurrently with agent", .Committed) ||
	   !desktop_action(sh, f, "Authorize launch once", .Pending) {return fail("ordinary Busy or concurrent B")}
	b, second := desktop_fixture_start(d, f.outcome.desktop.key, 2, "b")
	if !second || b.ticket != f.outcome.ticket {return fail("session B never dispatched")}
	br, _ := b.outcome.run.(app.Instance_Run)
	// Dispatch is a child observation. Wait for the Instances feed to publish
	// both Running rows before clicking a control stamped with its generation.
	if !desktop_history(sh, 2, ar.binding.digests, running = true) {
		return fail("Instances did not publish both running sessions before reload")
	}
	if !desktop_action(sh, f, "Reload for future runs", .Committed) {return fail("future reload preview refused")}
	declined, reviewed := desktop_reload_preview(sh, f.outcome.desktop.key)
	if !reviewed {return fail("future reload review for the running cohort was not published")}
	dismiss := declined.key
	dismiss.verb = instances_screen.DESKTOP_DISMISS
	if !desktop_action(sh, f, "Back", .Completed) || f.outcome.desktop.key != dismiss ||
	   !desktop_history(sh, 2, ar.binding.digests, running = true) {
		return fail("discarding the reload review changed the selection or running sessions")
	}
	for row in jobs.snapshot(d.table, app.desktop_observe(&d.runtime)) {
		if row.ticket != 0 && row.mode == .Instance_Reload {return fail("discarded reload dispatched a child")}
	}
	if !desktop_action(sh, f, "Reload for future runs", .Committed) {return fail("future reload preview refused")}
	replacement, fresh := desktop_reload_preview(sh, f.outcome.desktop.key)
	if !fresh || replacement.key.target <= declined.key.target || replacement.digests != declined.digests ||
	   replacement.prior != declined.prior {
		return fail("fresh reload review did not publish the same candidate for the running cohort")
	}
	if !desktop_action(sh, f, "Apply for future runs", .Pending) || f.outcome.desktop.key != replacement.key {
		return fail("future reload confirmation did not admit the reviewed candidate")
	}
	reload, reloaded := desktop_reaped(d, f.outcome.ticket, .Instance_Reload, 8*time.Second)
	if !reloaded || reload.outcome.state != .Completed || reload.wait_status != 0 ||
	   reload.outcome.key != replacement.key || reload.outcome.run != {} || reload.blocked {
		desktop_job_diagnostics(d)
		return fail("reviewed replacement did not complete as a selection-only job")
	}
	selected := replacement.prior
	selected.selected, selected.selection_revision, selected.digests = true, selected.revision, replacement.digests
	if !desktop_pinned_history(sh, selected, replacement.key.section_generation, {{br, .Running}, {ar, .Running}}) ||
	   !desktop_sessions_held(d, {a, b}) {
		desktop_job_diagnostics(d)
		return fail("reviewed replacement and original running sessions were not published together")
	}
	if !desktop_action(sh, f, "Run concurrently with agent", .Committed) ||
	   !desktop_action(sh, f, "Authorize launch once", .Pending) {return fail("replacement was not used by C")}
	c, third := desktop_fixture_start(d, f.outcome.desktop.key, 3, "c")
	if !third || c.ticket != f.outcome.ticket {return fail("session C never dispatched")}
	cr, _ := c.outcome.run.(app.Instance_Run)
	if ar.binding.digests != br.binding.digests || ar.binding.digests == cr.binding.digests ||
	   cr.binding.digests != replacement.digests || ar.binding.revision != cr.binding.revision {
		return fail("session digest drift")
	}
	if !desktop_pinned_history(sh, selected, replacement.key.section_generation,
		{{cr, .Running}, {br, .Running}, {ar, .Running}}) ||
	   !desktop_sessions_held(d, {a, b, c}) {
		desktop_job_diagnostics(d)
		return fail("all three exact running sessions were not published before stop")
	}
	if !desktop_click(sh, "Older") || !desktop_click(sh, "Older") ||
	   !desktop_click(sh, "Stop this session") || f.bad || f.next != f.refuse_stop_panel ||
	   !desktop_sessions_held(d, {a, b, c}) {
		return fail("declining the exact older session stop changed the running cohort")
	}
	if !desktop_action(sh, f, "Stop this session", .Requested) || f.outcome.desktop.run != a.outcome.run ||
	   f.outcome.desktop.key.verb != instances_screen.DESKTOP_STOP_SESSION ||
	   f.outcome.desktop.key.target != 3 || f.outcome.desktop.key.expected_revision != ar.binding.revision ||
	   f.outcome.desktop.key.stamp != replacement.key.stamp ||
	   f.outcome.desktop.key.section_generation <= replacement.key.section_generation ||
	   !desktop_sessions_held(d, {b, c}) {
		desktop_job_diagnostics(d)
		return fail("exact older session stop refused")
	}
	for work in ([2]string{"b", "c"}) {
		if os.write_entire_file(fmt.tprintf("%s/%s/release", f.scratch, work), {1}) != nil {return 1}
	}
	for row, i in ([3]jobs.Observation{a, b, c}) {
		settled, ended := desktop_reaped(d, row.ticket, row.mode)
		expected := app.Desktop_State.Cancelled if i == 0 else .Completed
		if !ended || settled.outcome.run != row.outcome.run || settled.outcome.state != expected ||
		   (i > 0 && settled.wait_status != 0) {return fail("wrong durable winner or missing exact reap")}
		if !emit(struct {session: int, ticket: u64, wait_status: i32, state: app.Desktop_State}{
			i+1, row.ticket, settled.wait_status, expected}) {return 1}
	}
	// The jobs table can settle before the Instances feed publishes the
	// terminal rows. Open Timeline with the generation that shows those rows.
	if !desktop_pinned_history(sh, selected, replacement.key.section_generation,
		{{cr, .Completed}, {br, .Completed}, {ar, .Cancelled}}) {
		return fail("terminal instance history was not published before opening Timeline")
	}
	if f.bad || f.count != f.next || !desktop_action(sh, f, "Open Timeline", .Committed) ||
	   f.outcome.desktop.run != a.outcome.run || !desktop_timeline(sh, a.outcome.run, 1, .Cancelled) {
		return fail("oldest cancelled session did not open in Timeline")
	}
	return 0
}

desktop_withhold :: proc(sh: ^shell.Shell, d: ^kit.Desktop_Session, f: ^Desktop_Fixture) -> bool {
	if !desktop_action(sh, f, "Run with agent", .Committed) || !desktop_click(sh, "Settings") {return false}
	stamp := app.desktop_observe(&d.runtime)
	offer := jobs.offer_snapshot(d.table, stamp)
	if offer.serial == 0 || offer.source != INSTANCE_SOURCE || offer.mode != .Instance_Run {return false}
	before := f.outcome.ticket
	if !desktop_click(sh, "Start local workflow") ||
	   !desktop_wait_action(sh, f, before, "decline instance offer in Settings", .Completed) {return false}
	dismissed := offer.key
	dismissed.verb = instances_screen.DESKTOP_DISMISS
	if f.next != f.refuse_panel || f.outcome.desktop.key != dismissed ||
	   jobs.offer_snapshot(d.table, stamp).serial != 0 {return false}
	for row in jobs.snapshot(d.table, stamp) {
		if row.ticket != 0 {return false}
	}
	return desktop_click(sh, "Instances")
}

Reload_Preview :: struct {
	key: app.Desktop_Key,
	digests: app.Desktop_Digests,
	prior: app.Desktop_Instance,
}

desktop_reload_preview :: proc(sh: ^shell.Shell, key: app.Desktop_Key) -> (Reload_Preview, bool) {
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if data, ok := app.model_data(&sh.model, INSTANCE_SOURCE, instances_screen.Data); ok &&
		   data.desktop.preview_id != 0 && data.desktop.stamp == key.stamp &&
		   data.desktop.generation == key.section_generation && data.desktop.binding.revision == key.expected_revision {
			choice := &data.desktop.review.choice
			if choice.mode != .Instance_Reload || choice.instance != data.desktop.binding ||
			   choice.next_session != 0 || choice.active_count != 2 ||
			   choice.active_sessions != ([3]u64{1, 2, 0}) {return {}, false}
			pick := data.desktop.review.selected
			digests := app.Desktop_Digests{pick.revision, pick.instance}
			confirm := key
			confirm.verb, confirm.target = instances_screen.DESKTOP_AUTHORIZE, data.desktop.preview_id
			return {confirm, digests, data.desktop.binding}, digests != data.desktop.binding.digests
		}
		time.sleep(10*time.Millisecond)
	}
	return {}, false
}

desktop_history :: proc(sh: ^shell.Shell, count: int, digests: app.Desktop_Digests, running := false) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if data, ok := app.model_data(&sh.model, INSTANCE_SOURCE, instances_screen.Data); ok &&
		   data.desktop.binding.digests == digests && data.desktop.count == count &&
		   data.desktop.history[0].session == u64(count) {
			if !running {return true}
			exact := data.desktop.preview_id == 0
			for row, i in data.desktop.history[:count] {
				exact = exact && row.session == u64(count-i) && row.phase == .Running &&
					row.selected.revision == digests.revision && row.selected.instance == digests.instance
			}
			if exact {return true}
		}
		time.sleep(10*time.Millisecond)
	}
	return false
}

Pinned_Session :: struct {
	run: app.Instance_Run,
	phase: execution.Phase,
}

desktop_pinned_history :: proc(sh: ^shell.Shell, selected: app.Desktop_Instance, previous: u64,
	expected: []Pinned_Session) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if data, ok := app.model_data(&sh.model, INSTANCE_SOURCE, instances_screen.Data); ok &&
		   data.desktop.binding == selected && data.desktop.generation > previous &&
		   data.desktop.preview_id == 0 && data.desktop.count == len(expected) {
			exact := true
			for want, i in expected {
				ref, valid := instances_screen.session_reference(&data.desktop, u64(i+1))
				exact = exact && valid && ref == want.run && data.desktop.history[i].phase == want.phase
			}
			if exact {return true}
		}
		time.sleep(10*time.Millisecond)
	}
	fmt.eprintfln("expected selected revision %d, digests %x / %x and %d pinned sessions after generation %d",
		selected.revision, selected.digests.revision, selected.digests.instance, len(expected), previous)
	for want in expected {
		fmt.eprintfln("expected session %d: %v, revision %d, digests %x / %x", want.run.session, want.phase,
			want.run.binding.revision, want.run.binding.digests.revision, want.run.binding.digests.instance)
	}
	if data, ok := app.model_data(&sh.model, INSTANCE_SOURCE, instances_screen.Data); ok {
		shot := &data.desktop
		fmt.eprintfln("Instances generation %d preview %d revision %d digests %x / %x history count %d",
			shot.generation, shot.preview_id, shot.binding.revision,
			shot.binding.digests.revision, shot.binding.digests.instance, shot.count)
		for row in shot.history[:shot.count] {
			fmt.eprintfln("session %d: %v, revision %d, digests %x / %x",
				row.session, row.phase, row.revision, row.selected.revision, row.selected.instance)
		}
	}
	return false
}

desktop_sessions_held :: proc(d: ^kit.Desktop_Session, expected: []jobs.Observation) -> bool {
	rows := jobs.snapshot(d.table, app.desktop_observe(&d.runtime))
	for want in expected {
		found := false
		for row in rows {
			found = found || (row.ticket == want.ticket && row.pid == want.pid && row.busy &&
				!row.reaped && !row.blocked && row.outcome == want.outcome)
		}
		if !found {return false}
	}
	return true
}

desktop_job_diagnostics :: proc(d: ^kit.Desktop_Session) {
	for row, slot in jobs.snapshot(d.table, app.desktop_observe(&d.runtime)) {
		fmt.eprintfln("slot %d: ticket %d %v %v pid %d busy=%v reaped=%v blocked=%v wait=%d",
			slot, row.ticket, row.mode, row.outcome.state, row.pid, row.busy, row.reaped, row.blocked, row.wait_status)
	}
}

desktop_fixture_start :: proc(d: ^kit.Desktop_Session, key: app.Desktop_Key, number: u64, name: string) -> (jobs.Observation, bool) {
	f := (^Desktop_Fixture)(d.user)
	path, err := strings.clone_to_cstring(fmt.tprintf("%s/%s/claude.obs", f.scratch, name))
	if err != nil {return {}, false}
	defer delete(path)
	stamp := app.desktop_observe(&d.runtime)
	start := time.tick_now()
	for time.tick_since(start) < 10*time.Second {
		for row in jobs.snapshot(d.table, stamp) {
			if row.outcome.key != key || !row.busy || row.pid <= 1 || row.outcome.state != .Committed {continue}
			if ref, ok := row.outcome.run.(app.Instance_Run); ok && ref.session == number &&
			   posix.access(path, {}) == .OK {return row, true}
		}
		time.sleep(10*time.Millisecond)
	}
	return {}, false
}

desktop_timeline :: proc(sh: ^shell.Shell, run: app.Run_Reference, session: u64, expected: rs.Cause) -> bool {
	ref, exact := run.(app.Instance_Run)
	if !exact || ref.session != session {return false}
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if data, ok := app.model_data(&sh.model, timeline.ID, timeline.Data); ok &&
		   data.instance == ref && data.run == session && data.recorded && data.ending == expected {
			return true
		}
		time.sleep(10*time.Millisecond)
	}
	return false
}

desktop_sync :: proc(user: rawptr, slot: u8, phase: wh.Desktop_Slot_Phase, stage: wh.Desktop_Sync_Stage) {
	f := (^Desktop_Fixture)(user)
	label := fmt.tprintf("%v-%v", phase, stage)
	if label == f.cut {desktop_hold(f, slot, label)}
}

desktop_ack :: proc(user: rawptr, slot: u8, phase: wh.Desktop_Phase, sent: bool) {
	f := (^Desktop_Fixture)(user)
	label := fmt.tprintf("%v-%v", phase, sent)
	if label == f.cut {desktop_hold(f, slot, label)}
}

desktop_hold :: proc(f: ^Desktop_Fixture, slot: u8, label: string) {
	// Only the service thread reads the fixture's immutable cut and scratch.
	// A bounded release marker lets the controller kill either exact process.
	fmt.printf("cut %s %d\n", label, slot)
	path, err := strings.clone_to_cstring(fmt.tprintf("%s/release", f.scratch))
	if err != nil {return}
	defer delete(path)
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		if posix.access(path, {}) == .OK {return}
		time.sleep(10*time.Millisecond)
	}
}

desktop_catalog_stop :: proc(sh: ^shell.Shell, d: ^kit.Desktop_Session, f: ^Desktop_Fixture) -> int {
	work := desktop_path(f, "a", "")
	desktop_add(f, {.Panel, "Configured agent and model", f.model, "1"})
	desktop_add(f, {.Executable, "", "", desktop_path(f, "a", "/claude")})
	desktop_add(f, {.Panel, "Agent workspace", "", ""})
	desktop_add(f, {.Folder, "", "", work})
	desktop_add(f, {.Panel, "Private agent home", "", ""})
	desktop_add(f, {.Folder, "", "", desktop_path(f, "a", "/private")})
	desktop_add(f, {.Panel, "Review local workflow launch", "offlineAgent", ""})
	f.refuse_panel = f.count
	desktop_add(f, {.Panel, "Review local workflow launch", "offlineAgent", ""})
	if !desktop_click(sh, "Workflows") || !desktop_click(sh, "nightly-flow") ||
	   !desktop_click(sh, "Catalog actions") || !desktop_action(sh, f, "Configured agents", .Completed) ||
	   !desktop_click(sh, "Add default agent") || !desktop_action(sh, f, "Run", .Pending) ||
	   !desktop_click(sh, "Settings") || !desktop_click(sh, "Start local workflow") {
		return fail("Catalog agent review through Settings")
	}
	for row in jobs.snapshot(d.table, app.desktop_observe(&d.runtime)) {
		if row.ticket != 0 {return fail("withheld consent dispatched a job")}
	}
	if !desktop_click(sh, "Workflows") || !desktop_action(sh, f, "Discard preview", .Completed) ||
	   !desktop_action(sh, f, "Run", .Pending) || !desktop_click(sh, "Settings") ||
	   !desktop_click(sh, "Start local workflow") {return fail("fresh Catalog consent through Settings")}
	before := time.tick_now()
	for time.tick_since(before) < 8*time.Second {
		for row in jobs.snapshot(d.table, app.desktop_observe(&d.runtime)) {
			if row.mode == .Catalog_Run && row.busy {
				if r, ok := row.outcome.run.(app.Default_Run); ok && r.number != 0 {
					f.start_catalog = r.number
				}
			}
		}
		if f.start_catalog != 0 {break}
		time.sleep(10*time.Millisecond)
	}
	if f.start_catalog == 0 || f.bad || f.next != f.count {return fail("Catalog journal was not committed")}
	// The catalog job has been granted an actual offline executable. Stop
	// only after that executable has logged its dispatch.
	log, err := strings.clone_to_cstring(fmt.tprintf("%s/claude.obs", work))
	if err != nil {return 1}
	defer delete(log)
	before = time.tick_now()
	for posix.access(log, {}) != .OK {
		if time.tick_since(before) >= 8*time.Second {return fail("Catalog agent was not dispatched")}
		time.sleep(10*time.Millisecond)
	}
	if !desktop_click(sh, "Stop") {return fail("Settings Stop was not presented")}
	before = time.tick_now()
	for time.tick_since(before) < 8*time.Second {
		for row in jobs.snapshot(d.table, app.desktop_observe(&d.runtime)) {
			if row.mode == .Catalog_Run && row.outcome.state == .Cancelled && row.reaped &&
			   row.outcome.run == app.Run_Reference(app.Default_Run{f.start_catalog}) {
				if !desktop_click(sh, "Open Timeline") {return fail("Settings lost the cancelled run link")}
				return desktop_catalog_timeline(sh, f.start_catalog, row.wait_status)
			}
		}
		time.sleep(10*time.Millisecond)
	}
	return fail("Catalog stop did not settle from its own journal and wait")
}

desktop_catalog_timeline :: proc(sh: ^shell.Shell, number: u64, wait_status: i32) -> int {
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if data, ok := app.model_data(&sh.model, timeline.ID, timeline.Data); ok &&
		   data.run == number && data.instance == {} && data.recorded && data.ending == .Cancelled {
			return 0 if emit(struct {run: u64, wait_status: i32}{number, wait_status}) else 1
		}
		time.sleep(10*time.Millisecond)
	}
	return fail("Settings did not open the cancelled default journal")
}

desktop_path :: proc(f: ^Desktop_Fixture, name, suffix: string) -> string {
	if f.path_count >= len(f.paths) || len(f.scratch) + len(name) + len(suffix) + 1 >= len(f.paths[0]) {
		f.bad = true
		return ""
	}
	buf := &f.paths[f.path_count]
	f.path_count += 1
	return fmt.bprintf(buf[:], "%s/%s%s", f.scratch, name, suffix)
}
