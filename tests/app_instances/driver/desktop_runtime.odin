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
import settings "../../../odin/appscreens/settings"
import timeline "../../../odin/appscreens/timeline"
import approot "../../../odin/approot"
import shell "../../../odin/appshell"
import desktopapp "../../../odin/desktopapp"
import jobs "../../../odin/desktopjobs"
import rs "../../../odin/runstate"
import lc "../../../odin/localconfig"
import pv "../../../odin/providers"
import provider_store "../../../odin/providers/store"
import wh "../../../odin/workerhost"
import kit "../../app_shell/kit"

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
	refuse_panel: int,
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
	id, _ := pv.text_make("offline-fixture")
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
	if kind == .Panel && f.next == f.refuse_panel {return "", false}
	answer, err := strings.clone(p.answer, a)
	return answer, err == nil
}

desktop_screens :: proc() -> [4]shell.Screen {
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
	return {s, settings.SCREEN, timeline.SCREEN, workflows}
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
	desk := shell.Desk{
		user = f, pump = proc(_: rawptr, _: int) -> bool {return true},
		author_panel = proc(user: rawptr, p: shell.Author_Panel, a: mem.Allocator) -> (string, bool) {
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
	if !created {return 1}
	defer shell.shell_destroy(sh)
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
		row, started := desktop_fixture_start(d, 0, 1, "a")
		if !started || f.bad || f.next != f.count {return fail("running cut did not dispatch")}
		fmt.printf("dispatch %d\n", row.pid)
		start := time.tick_now()
		for time.tick_since(start) < 15*time.Second {
			if completed, ended := desktop_job_wait(d, 0, 1, nil, true); ended {
				return 0 if completed.outcome.state == .Completed else 1
			}
		}
		return fail("running cut timed out")
	case "desktop-reopen":
		if !desktop_click(sh, "Older") || !desktop_click(sh, "Older") ||
		   !desktop_click(sh, "Open Timeline") || !desktop_timeline(sh, 1, .Cancelled) {
			return fail("restart lost the oldest exact Timeline")
		}
		return 0
	case "desktop-cut":
		if !desktop_action(sh, f, "Run", .Committed) ||
		   !desktop_action(sh, f, "Authorize launch once", .Pending) {return fail("cut fixture was not admitted")}
		// The controller owns the fault. Success requires observed reaping if
		// the child alone is killed and the elected owner remains alive.
		row, settled := desktop_job_wait(d, 0, 1, nil, true)
		if !settled {return fail("cut did not reach a bounded disposition")}
		return 0 if emit(struct {wait_status: i32, reaped, blocked: bool}{row.wait_status, row.reaped, row.blocked}) else 1
	}
	return fail("unknown desktop fixture mode")
}

desktop_click :: proc(sh: ^shell.Shell, label: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if profile_click(sh, label) {return true}
		time.sleep(10*time.Millisecond)
	}
	fmt.eprintfln("missing presented target %s", label)
	return false
}

desktop_action :: proc(sh: ^shell.Shell, f: ^Desktop_Fixture, label: string, want: app.Desktop_State) -> bool {
	ticket := f.outcome.ticket
	if !desktop_click(sh, label) {return false}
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

desktop_job_wait :: proc(d: ^kit.Desktop_Session, after: u64, number: u64, launch_log: cstring, reaped: bool) -> (jobs.Observation, bool) {
	stamp := app.desktop_observe(&d.runtime)
	start := time.tick_now()
	for time.tick_since(start) < 10*time.Second {
		for row in jobs.snapshot(d.table, stamp) {
			if row.ticket <= after || row.mode == .Instance_Reload {continue}
			if reaped && row.reaped && !row.busy {
				if ref, ok := row.outcome.run.(app.Instance_Run); ok && ref.session != number {continue}
				return row, true
			}
			if !reaped {
				if ref, ok := row.outcome.run.(app.Instance_Run); ok && ref.session == number && row.busy &&
				   (launch_log == nil || posix.access(launch_log, {}) == .OK) {return row, true}
			}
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
	choice := "legacy 1" if legacy else "1"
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
	desktop_agent_review(f, "b", "Run concurrently", false)
	desktop_add(f, {.Definition, "", "", desktop_path(f, "reload.json", "")})
	desktop_agent_review(f, "c", "Run concurrently", false)
	desktop_add(f, {.Panel, "Stop this session", "", ""})
	if !desktop_action(sh, f, "Run with agent", .Committed) || !desktop_click(sh, "Settings") ||
	   !desktop_click(sh, "Start local workflow") {return fail("Settings did not consume the reviewed legacy launch")}
	a, first := desktop_fixture_start(d, 0, 1, "a")
	if !first {return fail("session A never dispatched")}
	if !desktop_click(sh, "Instances") ||
	   !desktop_action(sh, f, "Run", .Busy) ||
	   !desktop_action(sh, f, "Run concurrently with agent", .Committed) ||
	   !desktop_action(sh, f, "Authorize launch once", .Pending) {return fail("ordinary Busy or concurrent B")}
	b, second := desktop_fixture_start(d, a.ticket, 2, "b")
	if !second {return fail("session B never dispatched")}
	if !desktop_action(sh, f, "Reload for future runs", .Committed) ||
	   !desktop_action(sh, f, "Apply for future runs", .Pending) {return fail("future reload refused")}
	start := time.tick_now()
	reloaded := false
	for time.tick_since(start) < 8*time.Second {
		for row in jobs.snapshot(d.table, app.desktop_observe(&d.runtime)) {
			if row.mode == .Instance_Reload && row.reaped && row.outcome.state == .Completed && row.wait_status == 0 {reloaded = true}
		}
		if reloaded {break}
		time.sleep(10*time.Millisecond)
	}
	if !reloaded || !desktop_action(sh, f, "Run concurrently with agent", .Committed) ||
	   !desktop_action(sh, f, "Authorize launch once", .Pending) {return fail("replacement was not used by C")}
	c, third := desktop_fixture_start(d, b.ticket, 3, "c")
	if !third {return fail("session C never dispatched")}
	ar, _ := a.outcome.run.(app.Instance_Run)
	br, _ := b.outcome.run.(app.Instance_Run)
	cr, _ := c.outcome.run.(app.Instance_Run)
	if ar.binding.digests != br.binding.digests || ar.binding.digests == cr.binding.digests {return fail("session digest drift")}
	// Wait for the history publication that contains all three exact sessions.
	begin := time.tick_now()
	for time.tick_since(begin) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if data, ok := app.model_data(&sh.model, instances_screen.SCREEN.source.id, instances_screen.Data); ok &&
		   data.desktop.count == 3 && data.desktop.history[0].session == 3 {break}
		time.sleep(10*time.Millisecond)
	}
	if !desktop_click(sh, "Older") || !desktop_click(sh, "Older") ||
	   !desktop_action(sh, f, "Stop this session", .Requested) {return fail("exact older session stop refused")}
	for work in ([2]string{"b", "c"}) {
		if os.write_entire_file(fmt.tprintf("%s/%s/release", f.scratch, work), {1}) != nil {return 1}
	}
	for row, i in ([3]jobs.Observation{a, b, c}) {
		settled, ended := desktop_job_wait(d, row.ticket-1, u64(i+1), nil, true)
		expected := app.Desktop_State.Cancelled if i == 0 else .Completed
		if !ended || settled.ticket != row.ticket || settled.outcome.state != expected ||
		   (i > 0 && settled.wait_status != 0) {return fail("wrong durable winner or missing exact reap")}
		if !emit(struct {session: int, ticket: u64, wait_status: i32, state: app.Desktop_State}{
			i+1, row.ticket, settled.wait_status, expected}) {return 1}
	}
	if f.bad || f.count != f.next || !desktop_click(sh, "Open Timeline") ||
	   !desktop_timeline(sh, 1, .Cancelled) {return fail("oldest cancelled session did not open in Timeline")}
	return 0
}

desktop_fixture_start :: proc(d: ^kit.Desktop_Session, ticket, number: u64, name: string) -> (jobs.Observation, bool) {
	f := (^Desktop_Fixture)(d.user)
	path, err := strings.clone_to_cstring(fmt.tprintf("%s/%s/claude.obs", f.scratch, name))
	if err != nil {return {}, false}
	defer delete(path)
	return desktop_job_wait(d, ticket, number, path, false)
}

desktop_timeline :: proc(sh: ^shell.Shell, session: u64, expected: rs.Cause) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < 8*time.Second {
		_ = shell.shell_turn({phase = .Live}, sh)
		if data, ok := app.model_data(&sh.model, timeline.ID, timeline.Data); ok &&
		   data.instance.session == session && data.run == session && data.recorded && data.ending == expected {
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
