#+build darwin
// The window shell of the Noko app: status item, sidebar, input and the frame
// builder. Screens are packages that export a Screen.
// docs/migration/noko-app-shell.md, sections 4 and 6.4.
//
// Gekko is reached only through vendor/emaki/odin/gekko: the same package by
// another path would be a second copy with its own classes.
package appshell

import "core:mem"

import appmodel "../appmodel"
import ui "../../vendor/emaki/odin/gekko/ui"
import window "../../vendor/emaki/odin/gekko/window"

MAX_SCREENS :: 9

MUTANT :: #config(APPSHELL_MUTANT, "")

// One entry of the registration list. All strings are static. create, destroy,
// build, event and menu run on the main thread and must not open a file, wait or
// start a process.
Screen :: struct {
	title:   string,
	source:  appmodel.Source, // source.id names the screen
	create:  proc(a: mem.Allocator) -> (state: rawptr, ok: bool),
	destroy: proc(state: rawptr, a: mem.Allocator),
	build:   proc(state: rawptr, v: ^View, f: ^Frame),
	event:   proc(state: rawptr, v: ^View, e: Event) -> (redraw: bool),
	// Optional synchronous invalidation before a shell-wide refresh.
	refresh: proc(state: rawptr, v: ^View),
	menu:    proc(state: rawptr, v: ^View, m: ^Menu), // may be nil
	// A completion for the active screen's current Desk ticket. Runs on the
	// main thread after the desktop pump and model updates.
	passkey_ready: proc(state: rawptr, v: ^View, ticket: u64) -> (redraw: bool), // may be nil
	// The id of another source whose data or health build reads, "" for none. A
	// change of it rebuilds this screen while it is active.
	uses:    string,
	// Present this Source's exact review when Settings invokes it.
	review_offer: proc(state: rawptr, view: ^View, key: appmodel.Desktop_Key) -> bool,
}

// Valid for one call.
View :: struct {
	shell:   ^Shell,
	section: int,
	area:    ui.Rect,
	theme:   ^Theme,
	selection: appmodel.Desktop_Stamp,
	generation: u64,
}

// What the screen last built is on screen: no rebuild, resize or failed build
// is pending. A confirmation is answered only then.
view_presented :: proc(v: ^View) -> bool {
	sh := v.shell
	return sh.content_valid && !sh.dirty && !sh.shown_pending && shell_current(sh) &&
		(appmodel.hub_env(sh.model.hub).desktop == nil || (v.selection == sh.selection && v.generation == sh.generation))
}

// Refuse content input until a fresh frame is committed.
view_invalidate :: proc(v: ^View) {
	if v.section != v.shell.active {return}
	drop_content(v.shell)
	v.shell.dirty = true
}

// Borrowed until the next model update.
view_data :: proc(v: ^View, id: string, $T: typeid) -> (^T, bool) {
	if !shell_current(v.shell) || v.selection != v.shell.selection || v.selection != v.shell.model.selection {return nil, false}
	return appmodel.model_data(&v.shell.model, id, T)
}

// Tells whether view_data returns the data it returned before. 0: no data.
view_revision :: proc(v: ^View, id: string) -> u64 {
	return appmodel.model_revision(&v.shell.model, id)
}

// "" when the last read worked. Borrowed for this call.
view_problem :: proc(v: ^View) -> string {
	return problem_of(&v.shell.model.health[v.section])
}

// The same for the source with this id, "" also when there is none. Borrowed
// until the next model update.
view_problem_of :: proc(v: ^View, id: string) -> string {
	health, ok := appmodel.model_health(&v.shell.model, id)
	return problem_of(health) if ok else ""
}

@(private)
problem_of :: proc(health: ^appmodel.Health) -> string {
	if !health.failed {return ""}
	return appmodel.problem_text(&health.problem)
}

// A menu provider reads something that no publication changes: build the menu
// again on the next turn.
view_menu_changed :: proc(v: ^View) {
	v.shell.menu_stale = true
}

// The newest ticket of this screen's actions that the data and problem now held
// were read after. An outcome alone does not move it. 0: none.
view_acted :: proc(v: ^View) -> u64 {
	return v.shell.model.health[v.section].acted
}

// A refusal is remembered: once an outcome frees room while this screen is
// active, the shell draws one more frame, whose Shown lets the screen ask again.
view_post :: proc(v: ^View, verb: u8, key: u64) -> (ticket: u64, ok: bool) {
	if !view_current(v) {return 0, false}
	ticket, ok = appmodel.hub_post(v.shell.model.hub, v.section, verb, key, v.selection)
	if !ok {v.shell.refused += {v.section}}
	return
}

Event_Kind :: enum u8 {
	Click,
	Scroll,
	Key,
	Data,
	Outcome,
	Shown,
	Hidden,
	Open_Key,
}

Event :: struct {
	kind:      Event_Kind,
	target:    Target, // Click
	point:     [2]f32, // Click, Scroll
	dy:        f64, // Scroll
	precise:   bool,
	key:       u16, // Key: window.KEY_*
	modifiers: window.Modifiers,
	repeat:    bool,
	outcome:   appmodel.Outcome, // Outcome
	run:       appmodel.Run_Reference, // Open_Key: tagged local reference
	open:      u64, // Open_Key: chosen in the status menu
}

// kind 1 to 0xEF for screens, the shell uses the rest. key must be below 1<<56.
Target :: struct {
	kind: u8,
	key:  u64,
}

MAX_TARGET_KEY :: u64(1) << 56 - 1
