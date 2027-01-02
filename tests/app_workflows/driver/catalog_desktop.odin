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
	contains_also: string,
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
	if file != script.file || script.title != title ||
	   (script.contains != "" && !strings.contains(text, script.contains)) ||
	   (script.contains_also != "" && !strings.contains(text, script.contains_also)) {
		fmt.eprintfln("driver: prompt %d expected %q with its scripted content, received %q", fixture.next, script.title, title)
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
			point := ui.Point{r.left+r.width/2, r.top+r.height/2}
			if ui.window_pick(&sh.scene, point).id != command.id {continue}
			appshell.shell_pointer(sh, {kind = .Down, x = f64(point.x), y = f64(point.y)})
			appshell.shell_pointer(sh, {kind = .Up, x = f64(point.x), y = f64(point.y)})
			return true
		}
	}
	if !quiet {fmt.eprintfln("driver: no actionable %s", title)}
	return false
}

catalog_wait :: proc(sh: ^appshell.Shell, fixture: ^Catalog_Fixture, after: u64, expected: appmodel.Desktop_State, exact_graph: bool) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if fixture.bad {return false}
		if fixture.outcome.ticket > after && fixture.outcome.desktop.state != .None {
			if fixture.outcome.desktop.state != expected {
				fmt.eprintfln("driver: expected %v, received %v", expected, fixture.outcome.desktop.state)
				return false
			}
			return catalog_wait_publication(sh, fixture.outcome.ticket, exact_graph)
		}
		time.sleep(10*time.Millisecond)
	}
	return false
}

catalog_wait_publication :: proc(sh: ^appshell.Shell, ticket: u64, exact_graph: bool) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < WAIT {
		_ = appshell.shell_turn({phase = .Live}, sh)
		if sh.model.health[0].acted >= ticket && (!exact_graph || catalog_has_graph(sh, "bound", 1, .Exact)) {return true}
		time.sleep(10*time.Millisecond)
	}
	return false
}

catalog_action :: proc(sh: ^appshell.Shell, fixture: ^Catalog_Fixture, label: string, expected: appmodel.Desktop_State, exact_graph := false) -> bool {
	after := fixture.outcome.ticket
	if !catalog_click_label(sh, label) {return false}
	if catalog_wait(sh, fixture, after, expected, exact_graph) {return true}
	fmt.eprintfln("driver: %q did not settle as %v after prompt %d", label, expected, fixture.next)
	return false
}

Catalog_Graph :: enum {Exact, Needs_Inputs, Plain}

// A list change can publish the action result before the graph read. Require
// the graph of this exact row in the same snapshot.
catalog_has_graph :: proc(sh: ^appshell.Shell, id: string, sequence: i64, expected: Catalog_Graph) -> bool {
	data, ok := appmodel.model_data(&sh.model, flows.SCREEN.source.id, flows.Data)
	if !ok {return false}
	g := &data.graph
	for row in data.workflows {
		if row.id != id || row.sequence != sequence || g.key != row.key || g.row_sequence != sequence {continue}
		if expected == .Needs_Inputs {
			return !data.desktop.full_input_detail && len(g.steps) == 0 &&
				g.problem == "The steps need inputs or permissions. See: noko workflow show bound"
		}
		if g.sequence != sequence || g.problem != "" || len(g.steps) != 1 || g.steps[0].kind != .Text {return false}
		if expected == .Exact {return data.desktop.full_input_detail && g.steps[0].name == "s"}
		return !data.desktop.full_input_detail && g.steps[0].name == "start"
	}
	return false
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

catalog_offscreen_shell :: proc(session: ^kit.Session, f: ^Catalog_Fixture) -> (^appshell.Shell, bool) {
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
	return appshell.shell_create(screens[:], session.hub, desk, context.allocator)
}

catalog_desktop_body :: proc(session: ^kit.Session, user: rawptr) -> int {
	f := (^Catalog_Fixture)(user)
	sh, made := catalog_offscreen_shell(session, f)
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
	if !catalog_input_journey(sh, f) {return 1}
	if f.bad || f.next != len(f.prompts) {return fail("unexpected or unused native panel prompts")}
	if !emit(struct {case_name: string, prompts: int}{"desktop catalog", f.next}) {return 1}
	return 0
}

INPUT_PROMPTS :: [?]Catalog_Prompt{
	{title = "Parameter name", answer = "p"},
	{title = "Review inputs", contains = "p = \"\""},
	{title = "Remove input", answer = "p"},
	{title = "Parameter name", answer = "p"},
	{title = "Public parameter value", answer = "one=two"},
	{title = "Allow dependency", answer = "offline"},
	{title = "Review inputs", contains = "p = \"one=two\"\nAllow dependency offline"},
}

catalog_input_journey :: proc(sh: ^appshell.Shell, f: ^Catalog_Fixture) -> bool {
	if !catalog_click_label(sh, "bound") || !catalog_click_label(sh, "Edit inputs") ||
	   !catalog_click_label(sh, "Set empty") || !catalog_action(sh, f, "Review and load inputs", .Refused) ||
	   !catalog_click_label(sh, "Edit inputs") || !catalog_click_label(sh, "Remove parameter") ||
	   !catalog_click_label(sh, "Add parameter") || !catalog_click_label(sh, "Add allowed dependency") ||
	   !catalog_action(sh, f, "Review and load inputs", .Completed, exact_graph = true) {
		_ = fail("exact parameter and dependency did not load")
		return false
	}
	return true
}

catalog_desktop :: proc(home, scratch: string) -> int {
	path := fmt.tprintf("%s/source.json", scratch)
	if os.write_entire_file(path, transmute([]u8)string(LOCAL_SOURCE)) != nil {return fail("cannot write offline definition")}
	registration_prompts := [?]Catalog_Prompt{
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
	}
	input_prompts := INPUT_PROMPTS
	prompts: [len(registration_prompts)+len(input_prompts)]Catalog_Prompt
	copy(prompts[:], registration_prompts[:])
	copy(prompts[len(registration_prompts):], input_prompts[:])
	fixture := Catalog_Fixture{path = path, prompts = prompts[:]}
	flows.catalog_desktop_bind({choose_file = catalog_pick})
	return catalog_offscreen_session(home, &fixture, catalog_desktop_body)
}

catalog_offscreen_session :: proc(home: string, fixture: ^Catalog_Fixture, body: proc(^kit.Session, rawptr) -> int) -> int {
	fixture.stamp = {
		root = {1, 1}, profile_n = 5, selection_generation = 1,
	}
	fixture.stamp.owner[0] = 1
	copy(fixture.stamp.profile[:], "local")
	// lifetime: fixture, prompts and runtime outlive the joined native Source.
	runtime := appmodel.Desktop_Runtime{owner = fixture,
		observe = proc(p: rawptr) -> appmodel.Desktop_Stamp {return (^Catalog_Fixture)(p).stamp},
		selection = proc(p: rawptr, stamp: appmodel.Desktop_Stamp, u: rawptr, commit: appmodel.Desktop_Commit) -> bool {
			return (^Catalog_Fixture)(p).stamp == stamp && commit(u)
		},
	}
	sources := [?]appmodel.Source{flows.SCREEN.source}
	code, ended := kit.session_run(kit.production(), LIVE, {home = home, desktop = &runtime}, sources[:], body, fixture)
	if ended == .Stuck {os.exit(1)}
	return code
}

BOUND_SOURCE :: `{"format":"noko-plan-1","id":"bound","entryStepId":"s","requires":["offline"],"nodes":[{"id":"n","kind":"literal","text":{"param":"p"}}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[],"parameters":[{"name":"p","type":"text"}]}`

// Seed a parameterized definition through the public catalog writer. The
// ordinary register command intentionally takes no runtime inputs.
catalog_desktop_seed :: proc(home: string) -> int {
	bindings := [1]fp.Binding{{"p", "one=two"}}
	dependencies := [1]string{"offline"}
	items := [1]catalog.Change_Item{{id = "bound", bytes = transmute([]u8)string(BOUND_SOURCE),
		inputs = {bindings[:], dependencies[:]},
	}}
	snapshot, seeded := catalog_seed_items(home, items[:])
	if !seeded {return fail("fixture typed definition was refused")}
	token: [32]u8
	const_hex := "0123456789abcdef"
	for b, i in snapshot.authority {
		token[2*i] = const_hex[b>>4]
		token[2*i+1] = const_hex[b&15]
	}
	return 0 if emit(struct {snapshot: string}{fmt.tprintf("%s/bound/1", string(token[:]))}) else 1
}

catalog_seed_items :: proc(home: string, items: []catalog.Change_Item, initialize := false) -> (catalog.Snapshot, bool) {
	config, c, _ := approot.open_explained(home, .Catalog_Config, initialize)
	if c != .Ready {return {}, false}
	store, d, _ := approot.open_explained(home, .Catalog_Store, initialize)
	if d != .Ready {
		_ = posix.close(posix.FD(config))
		return {}, false
	}
	result, seeded := catalog_seed_open(config, store, items, initialize)
	closed_config := posix.close(posix.FD(config)) == .OK
	closed_store := posix.close(posix.FD(store)) == .OK
	if !closed_config || !closed_store || !seeded {return {}, false}
	return result, true
}

catalog_seed_open :: proc(config, store: i32, items: []catalog.Change_Item, initialize: bool) -> (catalog.Snapshot, bool) {
	cs, ds: posix.stat_t
	if posix.fstat(posix.FD(config), &cs) != .OK || posix.fstat(posix.FD(store), &ds) != .OK {
		return {}, false
	}
	root := catalog.Verified_Root{
		config_fd = config, store_fd = store,
		config_device = u64(cs.st_dev), config_inode = u64(cs.st_ino),
		device = u64(ds.st_dev), inode = u64(ds.st_ino),
	}
	owner: catalog.Owner
	e: catalog.Error
	if initialize {owner, e = catalog.init_user(root)} else {owner, e = catalog.open(root, .Existing, context.allocator)}
	if e != .None {return {}, false}
	request: catalog.Request_ID
	request[0] = 127
	r, applied := catalog.apply(&owner, {principal = "local", author = true}, request,
		{intent = .Import, items = items, reason = "native offline fixture"}, context.allocator)
	closed := catalog.close(&owner) == .None
	if applied != .None {return {}, false}
	defer catalog.release_receipt(&r)
	if !closed || len(r.items) != len(items) {return {}, false}
	for item in r.items {
		if item.key.id == "bound" && item.key.sequence == 1 {
			return {authority = item.key.authority, id = "bound", sequence = 1}, true
		}
	}
	return {}, false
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
		{title = "Review inputs", contains = "p = \"one=two\"\nAllow dependency offline"},
		{title = "Review local workflow launch", contains = "Workflow bound",
			contains_also = "p = \"one=two\"\nAllow dependency offline"},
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
	    !catalog_action(sh, f, "Review and load inputs", .Completed, exact_graph = true)) {return fail("could not load the exact inputs")}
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
