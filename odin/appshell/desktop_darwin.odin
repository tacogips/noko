#+build darwin
package appshell

import "core:mem"
import appmodel "../appmodel"
import appservice "../appservice"

File_Purpose :: enum u8 {Definition, Agent_Executable}

// Set before shell_run. The host retains the elected owner until all services
// have joined and the shell has been destroyed.
shell_bind_owner :: proc(sh: ^Shell, owner: ^appservice.Desktop_Owner) {
	sh.owner = owner
}

@(private)
accept_open :: proc(user: rawptr) -> bool {
	sh := (^Shell)(user)
	if !sh.attached || sh.intents.quit {return false}
	menu_choose(sh, ID_OPEN)
	return true
}

@(private)
shell_current :: proc(sh: ^Shell) -> bool {
	runtime := appmodel.hub_env(sh.model.hub).desktop
	if runtime == nil {return true}
	current := appmodel.desktop_observe(runtime)
	return current != {} && current == sh.selection
}

@(private)
shell_selection :: proc(sh: ^Shell) -> bool {
	runtime := appmodel.hub_env(sh.model.hub).desktop
	stamp := appmodel.desktop_observe(runtime)
	if stamp == sh.selection {return false}
	sh.selection = stamp
	appmodel.hub_invalidate_selection(sh.model.hub)
	drop_content(sh)
	cancel_passkey(sh)
	for i in 0 ..< sh.count {send_event(sh, i, {kind = .Hidden})}
	sh.published.count = 0
	sh.menu_stale, sh.dirty = true, true
	appmodel.hub_refresh(sh.model.hub)
	return true
}

view_current :: proc(v: ^View) -> bool {
	return shell_current(v.shell) && v.selection == v.shell.selection
}

view_desktop_stamp :: proc(v: ^View) -> appmodel.Desktop_Stamp {
	return v.shell.selection if view_current(v) else appmodel.Desktop_Stamp{}
}

view_post_desktop :: proc(v: ^View, key: appmodel.Desktop_Key, value: []u8 = nil, input: []u8 = nil) -> (u64, bool) {
	if !view_presented(v) || key.stamp != view_desktop_stamp(v) {return 0, false}
	ticket, ok := appmodel.hub_post_desktop(v.shell.model.hub, v.section, key, value, input)
	if !ok {v.shell.refused += {v.section}}
	return ticket, ok
}

@(private)
panel_result :: proc(v: ^View, text: string, ok: bool, a: mem.Allocator) -> (string, bool) {
	if ok && view_presented(v) {return text, true}
	if text != "" {delete(text, a)}
	return "", false
}

view_choose_file :: proc(v: ^View, purpose: File_Purpose, a: mem.Allocator) -> (string, bool) {
	desk := &v.shell.desk
	if !view_presented(v) || desk.choose_file == nil {return "", false}
	path, ok := desk.choose_file(desk.user, purpose, a)
	ok = ok && len(path) > 0 && len(path) < 1024 && path[0] == '/'
	if ok {
		for ch in transmute([]u8)path {if ch == 0 {ok = false; break}}
	}
	return panel_result(v, path, ok, a)
}

// Preserve the ordinary Open_Key event. The exact instance reference has a
// separate field, so it cannot become a default run of the same number.
view_open_run :: proc(v: ^View, stamp: appmodel.Desktop_Stamp, run: appmodel.Run_Reference) -> bool {
	sh := v.shell
	if v.section != sh.active || !view_current(v) || stamp == {} || stamp != sh.selection || !appmodel.run_reference_valid(run) {return false}
	for screen, i in sh.screens[:sh.count] {
		if screen.source.id != "timeline" {continue}
		set_active(sh, i)
		send_event(sh, i, {kind = .Open_Key, run = run, outcome = {desktop = {key = {stamp = stamp}, run = run}}})
		sh.dirty, sh.intents.open = true, true
		return true
	}
	return false
}

// The originating screen supplies the same panel used for its own Run action.
view_review_offer :: proc(v: ^View, source: string, key: appmodel.Desktop_Key) -> bool {
	sh := v.shell
	if sh.active != v.section || !view_presented(v) || key.stamp != sh.selection {return false}
	for &screen, i in sh.screens[:sh.count] {
		if screen.source.id != source || screen.review_offer == nil {continue}
		origin := view_of(sh, i)
		return screen.review_offer(sh.states[i], &origin, key) && view_presented(v)
	}
	return false
}
