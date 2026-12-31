#+build darwin
package main

import "core:fmt"
import "core:encoding/hex"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import "core:sys/posix"

import approot "../../../odin/approot"
import catalog "../../../odin/catalog"
import fp "../../../odin/flowplan"
import rh "../../../odin/runhost"

import appmodel "../../../odin/appmodel"
import flows "../../../odin/appscreens/flows"
import settings "../../../odin/appscreens/settings"
import timeline "../../../odin/appscreens/timeline"
import desktopapp "../../../odin/desktopapp"
import jobs "../../../odin/desktopjobs"
import appshell "../../../odin/appshell"
import paint "../../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../../vendor/emaki/odin/gekko/ui"
import kit "../../app_shell/kit"

Catalog_Prompt :: struct {
	title, answer, contains: string,
	file, cancel, replace_source: bool,
}

Catalog_Fixture :: struct {
	stamp: appmodel.Desktop_Stamp,
	path: string,
	target: string,
	prompts: []Catalog_Prompt,
	next: int,
	bad: bool,
	outcome: appmodel.Outcome,
}

LOCAL_SOURCE :: `{"format":"noko-local-v1","id":"from-file","entryStepId":"start","nodes":[{"id":"value","kind":"literal","text":"desktop fixture"}],"steps":[{"id":"start","nodeId":"value"}],"transitions":[]}`
CHANGED_SOURCE :: `{"format":"noko-local-v1","id":"from-file","entryStepId":"start","nodes":[{"id":"value","kind":"literal","text":"changed after preview"}],"steps":[{"id":"start","nodeId":"value"}],"transitions":[]}`

catalog_prompt :: proc(fixture: ^Catalog_Fixture, file: bool, title, text: string, a: mem.Allocator) -> (string, bool) {
	if fixture.next >= len(fixture.prompts) {
		fixture.bad = true
		return "", false
	}
	script := fixture.prompts[fixture.next]
	fixture.next += 1
	if file != script.file || script.title != title || (script.contains != "" && !strings.contains(text, script.contains)) {
		fixture.bad = true
		return "", false
	}
	if script.replace_source &&
	   os.write_entire_file(fixture.path, transmute([]u8)string(CHANGED_SOURCE)) != nil {
		fixture.bad = true
		return "", false
	}
	if script.cancel {return "", false}
	answer, err := strings.clone(script.answer, a)
	return answer, err == nil
}

catalog_pick :: proc(v: ^appshell.View, executable: bool, a: mem.Allocator) -> (string, bool) {
	if executable {return "", false}
	return catalog_prompt((^Catalog_Fixture)(v.shell.desk.user), true, "Definition", "", a)
}

catalog_panel :: proc(user: rawptr, panel: appshell.Author_Panel, a: mem.Allocator) -> (string, bool) {
	return catalog_prompt((^Catalog_Fixture)(user), false, panel.title, panel.text, a)
}

catalog_click_label :: proc(sh: ^appshell.Shell, title: string, quiet := false) -> bool {
	_ = appshell.shell_turn({phase = .Live}, sh)
	pixels, e := appshell.shell_capture(sh, 1000, 740, 1)
	if e != .None {return false}
	paint.release(&pixels)
	for label in sh.frame.labels[:sh.frame.label_count] {
		if label.text != title {continue}
		for command in ui.window_commands(&sh.scene) {
			if command.kind != .Target {continue}
			r := command.rect
			if f32(label.baseline.x) < r.left || f32(label.baseline.x) >= r.left+r.width ||
			   f32(label.baseline.y) <= r.top || f32(label.baseline.y) > r.top+r.height {continue}
			x, y := f64(r.left+r.width/2), f64(r.top+r.height/2)
			appshell.shell_pointer(sh, {kind = .Down, x = x, y = y})
			appshell.shell_pointer(sh, {kind = .Up, x = x, y = y})
			return true
		}
	}
	if !quiet {fmt.eprintfln("driver: no actionable %s", title)}
	return false
}

catalog_wait :: proc(sh: ^appshell.Shell, fixture: ^Catalog_Fixture, after: u64, expected: appmodel.Desktop_State) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if fixture.bad {return false}
		if fixture.outcome.ticket > after && fixture.outcome.desktop.state != .None {
			if fixture.outcome.desktop.state != expected {
				fmt.eprintfln("driver: expected %v, received %v", expected, fixture.outcome.desktop.state)
				return false
			}
			return catalog_wait_publication(sh, fixture.outcome.ticket)
		}
		time.sleep(10*time.Millisecond)
	}
	return false
}

catalog_wait_publication :: proc(sh: ^appshell.Shell, ticket: u64) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if sh.model.health[0].acted >= ticket {return true}
		time.sleep(10*time.Millisecond)
	}
	return false
}

catalog_action :: proc(sh: ^appshell.Shell, fixture: ^Catalog_Fixture, label: string, expected: appmodel.Desktop_State) -> bool {
	after := fixture.outcome.ticket
	return catalog_click_label(sh, label) && catalog_wait(sh, fixture, after, expected)
}

catalog_wait_row :: proc(sh: ^appshell.Shell, id: string, sequence: i64) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if data, ok := appmodel.model_data(&sh.model, flows.SCREEN.source.id, flows.Data); ok {
			for row in data.workflows {
				if row.id == id && row.sequence == sequence {return true}
			}
		}
		time.sleep(10*time.Millisecond)
	}
	return false
}

catalog_desktop_body :: proc(session: ^kit.Session, user: rawptr) -> int {
	f := (^Catalog_Fixture)(user)
	screen := flows.SCREEN
	screen.event = proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
		if e.kind == .Outcome && e.outcome.desktop.state != .None {
			(^Catalog_Fixture)(v.shell.desk.user).outcome = e.outcome
		}
		return flows.SCREEN.event(state, v, e)
	}
	screens := [?]appshell.Screen{screen}
	desk := appshell.Desk{user = f, author_panel = catalog_panel,
		pump = proc(_: rawptr, _: int) -> bool {return true}}
	sh, made := appshell.shell_create(screens[:], session.hub, desk, context.allocator)
	if !made {return fail("catalog shell unavailable")}
	defer appshell.shell_destroy(sh)
	if !catalog_wait_row(sh, "seed", 1) ||
	   !catalog_click_label(sh, "Catalog actions") ||
	   !catalog_click_label(sh, "Preview file") || f.bad || f.next != 1 {return fail("cancelled Definition picker")}
	if !catalog_action(sh, f, "Preview file", .Pending) || !catalog_action(sh, f, "Import", .Stale) {
		return fail("changed source was not refused")
	}
	if !catalog_action(sh, f, "Preview file", .Pending) || !catalog_action(sh, f, "Import", .Completed) ||
	   !catalog_wait_row(sh, "desktop-file", 1) {return fail("file import did not reopen")}
	if !catalog_click_label(sh, "seed") ||
	   !catalog_action(sh, f, "Preview catalog revision", .Pending) ||
	   !catalog_action(sh, f, "Import", .Completed) ||
	   !catalog_wait_row(sh, "desktop-revision", 1) {return fail("catalog revision did not reopen")}
	if !catalog_click_label(sh, "seed") || !catalog_action(sh, f, "Activate", .Pending) ||
	   !catalog_action(sh, f, "Activate revision", .Completed) {return fail("activation did not settle")}
	if !catalog_click_label(sh, "bound") || !catalog_click_label(sh, "Edit inputs") ||
	   !catalog_click_label(sh, "Set empty") || !catalog_action(sh, f, "Review and load inputs", .Refused) ||
	   !catalog_click_label(sh, "Edit inputs") || !catalog_click_label(sh, "Remove parameter") ||
	   !catalog_click_label(sh, "Add parameter") || !catalog_click_label(sh, "Add allowed dependency") ||
	   !catalog_action(sh, f, "Review and load inputs", .Completed) {return fail("exact parameter and dependency did not load")}
	if data, ok := appmodel.model_data(&sh.model, flows.SCREEN.source.id, flows.Data); !ok ||
	   !data.desktop.full_input_detail || data.graph.problem != "" || len(data.graph.steps) == 0 {
		return fail("the input-bearing read did not build the actual graph")
	}
	if f.bad || f.next != len(f.prompts) {return fail("unexpected or unused native panel prompts")}
	if !emit(struct {case_name: string, prompts: int}{"desktop catalog", f.next}) {return 1}
	return 0
}

catalog_desktop :: proc(home, scratch: string) -> int {
	path := fmt.tprintf("%s/source.json", scratch)
	if os.write_entire_file(path, transmute([]u8)string(LOCAL_SOURCE)) != nil {return fail("cannot write offline definition")}
	prompts := [?]Catalog_Prompt{
		{title = "Definition", file = true, cancel = true},
		{title = "Definition", file = true, answer = path},
		{title = "Workflow ID", answer = "desktop-file"},
		{title = "Review catalog edit", contains = "Workflow desktop-file", replace_source = true},
		{title = "Definition", file = true, answer = path},
		{title = "Workflow ID", answer = "desktop-file"},
		{title = "Review catalog edit", contains = "Workflow desktop-file"},
		{title = "Catalog revision", answer = "1"},
		{title = "New copy ID", answer = "desktop-revision"},
		{title = "Review catalog edit", contains = "Origin seed / 1"},
		{title = "Activate workflow"},
		{title = "Parameter name", answer = "p"},
		{title = "Review inputs", contains = "p = \"\""},
		{title = "Remove input", answer = "p"},
		{title = "Parameter name", answer = "p"},
		{title = "Public parameter value", answer = "one=two"},
		{title = "Allow dependency", answer = "offline"},
		{title = "Review inputs", contains = "one=two"},
	}
	fixture := Catalog_Fixture{path = path, prompts = prompts[:], stamp = {
		root = {1, 1}, profile_n = 5, selection_generation = 1,
	}}
	fixture.stamp.owner[0] = 1
	copy(fixture.stamp.profile[:], "local")
	// lifetime: fixture, prompts and runtime outlive the joined native Source.
	runtime := appmodel.Desktop_Runtime{owner = &fixture,
		observe = proc(p: rawptr) -> appmodel.Desktop_Stamp {return (^Catalog_Fixture)(p).stamp},
		selection = proc(p: rawptr, stamp: appmodel.Desktop_Stamp, u: rawptr, commit: appmodel.Desktop_Commit) -> bool {
			return (^Catalog_Fixture)(p).stamp == stamp && commit(u)
		},
	}
	flows.catalog_desktop_bind({choose_file = catalog_pick})
	sources := [?]appmodel.Source{flows.SCREEN.source}
	code, _ := kit.session_run(kit.production(), LIVE, {home = home, desktop = &runtime}, sources[:], catalog_desktop_body, &fixture)
	return code
}

BOUND_SOURCE :: `{"format":"noko-plan-1","id":"bound","entryStepId":"s","requires":["offline"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`

// Seed a parameterized definition through the public catalog writer. The
// ordinary register command intentionally takes no runtime inputs.
catalog_desktop_seed :: proc(home: string) -> int {
	config, c, _ := approot.open_explained(home, .Catalog_Config, false)
	if c != .Ready {return fail("fixture catalog config unavailable")}
	store, d, _ := approot.open_explained(home, .Catalog_Store, false)
	if d != .Ready {
		_ = posix.close(posix.FD(config))
		return fail("fixture catalog store unavailable")
	}
	result := catalog_desktop_seed_open(config, store)
	closed_config := posix.close(posix.FD(config)) == .OK
	closed_store := posix.close(posix.FD(store)) == .OK
	if !closed_config || !closed_store {return fail("fixture catalog descriptors did not close")}
	return result
}

catalog_desktop_seed_open :: proc(config, store: i32) -> int {
	cs, ds: posix.stat_t
	if posix.fstat(posix.FD(config), &cs) != .OK || posix.fstat(posix.FD(store), &ds) != .OK {
		return fail("fixture catalog cannot be pinned")
	}
	root := catalog.Verified_Root{
		config_fd = config, store_fd = store,
		config_device = u64(cs.st_dev), config_inode = u64(cs.st_ino),
		device = u64(ds.st_dev), inode = u64(ds.st_ino),
	}
	owner, e := catalog.open(root, .Existing, context.allocator)
	if e != .None {return fail("fixture catalog did not open")}
	bindings := [1]fp.Binding{{"p", "one=two"}}
	dependencies := [1]string{"offline"}
	items := [1]catalog.Change_Item{{id = "bound", bytes = transmute([]u8)string(BOUND_SOURCE),
		inputs = {bindings[:], dependencies[:]},
	}}
	request: catalog.Request_ID
	request[0] = 127
	r, applied := catalog.apply(&owner, {principal = "local", author = true}, request,
		{intent = .Import, items = items[:], reason = "native offline fixture"}, context.allocator)
	if applied != .None {
		_ = catalog.close(&owner)
		return fail("fixture typed definition was refused")
	}
	defer catalog.release_receipt(&r)
	token: [32]u8
	const_hex := "0123456789abcdef"
	for b, i in r.items[0].key.authority {
		token[2*i] = const_hex[b>>4]
		token[2*i+1] = const_hex[b&15]
	}
	if catalog.close(&owner) != .None {return fail("fixture catalog did not close")}
	return 0 if emit(struct {snapshot: string}{fmt.tprintf("%s/bound/1", string(token[:]))}) else 1
}

// Reads through the same Workflows observer used before Open Timeline. The
// expected token and both digests come from independent direct argv output.
catalog_desktop_readback :: proc(home, token, revision, instance: string, want: appmodel.Desktop_State) -> int {
	coord, ok := rh.catalog_token_parse(token)
	if !ok || len(revision) != 64 || len(instance) != 64 {return fail("bad readback fixture identity")}
	id, fits := appmodel.desktop_text(coord.id)
	if !fits {return fail("bad readback fixture ID")}
	binding := appmodel.Desktop_Catalog{authority = coord.authority, id = id, sequence = coord.sequence}
	if _, decoded := hex.decode_into_buffer(transmute([]u8)revision, binding.digests.revision[:]); !decoded {return fail("bad revision digest")}
	if _, decoded := hex.decode_into_buffer(transmute([]u8)instance, binding.digests.instance[:]); !decoded {return fail("bad instance digest")}
	actual := flows.catalog_run_observe(home, 7, &binding, context.allocator)
	if actual != want {return fail(fmt.tprintf("durable readback %v, expected %v", actual, want))}
	return 0
}

// The public Catalog preview and Settings confirmation share the real owner,
// Source callbacks and installed companion. Timeline observes the saved run.
catalog_desktop_live_launch :: proc(home: string, wave: bool) -> int {
	fixture := Catalog_Fixture{target = "bound"}
	prompts := [?]Catalog_Prompt{
		{title = "Parameter name", answer = "p"},
		{title = "Public parameter value", answer = "one=two"},
		{title = "Allow dependency", answer = "offline"},
		{title = "Review inputs", contains = "one=two"},
		{title = "Review local workflow launch", contains = "Workflow bound"},
	}
	single := [?]Catalog_Prompt{{title = "Review local workflow launch", contains = "Workflow wave"}}
	fixture.prompts = prompts[:]
	if wave {fixture.target, fixture.prompts = "wave", single[:]}
	desktopapp.configure()
	screens := catalog_launch_screens()
	return kit.desktop_session_run(home, screens[:], LIVE, catalog_desktop_launch_body, &fixture)
}

catalog_launch_screens :: proc() -> [3]appshell.Screen {
	screen := flows.SCREEN
	screen.event = proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
		if e.kind == .Outcome && e.outcome.desktop.state != .None {
			(^Catalog_Fixture)(v.shell.desk.user).outcome = e.outcome
		}
		return flows.SCREEN.event(state, v, e)
	}
	return {screen, settings.SCREEN, timeline.SCREEN}
}

catalog_desktop_launch_body :: proc(session: ^kit.Session, desktop: ^kit.Desktop_Session) -> int {
	f := (^Catalog_Fixture)(desktop.user)
	screens := catalog_launch_screens()
	desk := appshell.Desk{user = f, author_panel = catalog_panel,
		pump = proc(_: rawptr, _: int) -> bool {return true}}
	sh, made := appshell.shell_create(screens[:], session.hub, desk, context.allocator)
	if !made {return fail("catalog launch shell unavailable")}
	defer appshell.shell_destroy(sh)
	if !catalog_wait_row(sh, f.target, 1) || !catalog_click_label(sh, f.target) ||
	   !catalog_click_label(sh, "Catalog actions") {return fail("the selected Catalog row was not presented")}
	if f.target == "bound" &&
	   (!catalog_click_label(sh, "Edit inputs") || !catalog_click_label(sh, "Add parameter") ||
	    !catalog_click_label(sh, "Add allowed dependency") ||
	    !catalog_action(sh, f, "Review and load inputs", .Completed)) {return fail("could not load the exact inputs")}
	if !catalog_action(sh, f, "Run", .Pending) ||
	   !catalog_click_label(sh, "Settings") || !catalog_wait_click(sh, "Start local workflow") {
		return fail("the displayed selection could not be authorized from Settings")
	}
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if f.bad {return fail("unexpected launch review prompt")}
		if data, ok := appmodel.model_data(&sh.model, flows.SCREEN.source.id, flows.Data); ok && data.desktop.launch == .Completed {
			ref, valid := data.desktop.timeline.(appmodel.Default_Run)
			if !valid || ref.number == 0 || f.next != len(f.prompts) {return fail("no confirmed default run reference")}
			if !catalog_wait_click(sh, "Open Timeline") {return fail("Settings run link missing")}
			return catalog_timeline(sh, desktop, ref.number)
		}
		time.sleep(10*time.Millisecond)
	}
	return fail("no durable catalog launch receipt")
}

catalog_wait_click :: proc(sh: ^appshell.Shell, label: string) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if catalog_click_label(sh, label, quiet = true) {return true}
		time.sleep(10*time.Millisecond)
	}
	return false
}

catalog_timeline :: proc(sh: ^appshell.Shell, desktop: ^kit.Desktop_Session, number: u64) -> int {
	stamp := appmodel.desktop_observe(&desktop.runtime)
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if data, ok := appmodel.model_data(&sh.model, timeline.ID, timeline.Data); ok &&
		   data.run == number && data.instance == {} && data.recorded && data.ending == .Succeeded {
			for row in jobs.snapshot(desktop.table, stamp) {
				if row.reaped && !row.blocked && row.wait_status == 0 && row.outcome.state == .Completed &&
				   row.outcome.run == appmodel.Run_Reference(appmodel.Default_Run{number}) {
					return 0 if emit(struct {run: u64}{number}) else 1
				}
			}
		}
		time.sleep(10*time.Millisecond)
	}
	return fail("Timeline or the exact child exit did not confirm the Settings launch")
}
