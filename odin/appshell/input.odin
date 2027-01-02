#+build darwin
// Pointer, scroll, key, focus and visibility input. The window hooks and the
// checks share these procedures.
package appshell

import appmodel "../appmodel"
import ime "../../vendor/emaki/odin/gekko/ime"
import paint "../../vendor/emaki/odin/gekko/scene_paint"
import ui "../../vendor/emaki/odin/gekko/ui"
import window "../../vendor/emaki/odin/gekko/window"

@(private)
point_of :: proc(x, y: f64) -> (ui.Point, bool) {
	nx, xok := window.narrow(x)
	ny, yok := window.narrow(y)
	return {nx, ny}, xok && yok
}

// A click is a release over the target that got the press.
@(private)
click :: proc(sh: ^Shell, id: ui.ID, point: ui.Point) {
	t := target_of(u64(id))
	switch t.kind {
	case KIND_SECTION:
		set_active(sh, int(t.key))
	case KIND_THEME:
		sh.theme = theme_for(!sh.theme.dark)
		sh.dirty = true
	case:
		send_event(sh, sh.active, {kind = .Click, target = t, point = point})
	}
}

shell_pointer :: proc(sh: ^Shell, e: window.Pointer) {
	_ = shell_selection(sh)
	p, ok := point_of(e.x, e.y)
	if !ok {return}
	#partial switch e.kind {
	case .Down:
		effects := ui.input_down(&sh.scene, p)
		for effect in effects.items[:effects.count] {
			if effect.kind == .Down {sh.pressed = effect.id}
		}
		ui.deliver(&sh.scene, effects, effect_sink, sh)
		if sh.pressed != ui.NO_ID && !sh.content_valid {
			kind := target_of(u64(sh.pressed)).kind
			if kind != KIND_SECTION && kind != KIND_THEME {
				ui.deliver(&sh.scene, ui.input_cancel(&sh.scene), effect_sink, sh)
				sh.pressed = ui.NO_ID
			}
		}
	case .Drag:
		ui.deliver(&sh.scene, ui.input_move(&sh.scene, p), effect_sink, sh)
	case .Up:
		effects := ui.input_up(&sh.scene, p)
		released := ui.NO_ID
		for effect in effects.items[:effects.count] {
			if effect.kind == .Up {released = effect.id}
		}
		ui.deliver(&sh.scene, effects, effect_sink, sh)
		pressed := sh.pressed
		sh.pressed = ui.NO_ID
		if released != ui.NO_ID && released == pressed && ui.window_pick(&sh.scene, p).id == released {
			kind := target_of(u64(released)).kind
			if sh.content_valid || kind == KIND_SECTION || kind == KIND_THEME {click(sh, released, p)}
		}
	}
	request_redraw(sh)
}

shell_scroll :: proc(sh: ^Shell, e: window.Scroll) {
	_ = shell_selection(sh)
	p, ok := point_of(e.x, e.y)
	if !ok || !shell_current(sh) || p.x < SIDEBAR {return}
	send_event(sh, sh.active, {kind = .Scroll, point = p, dy = e.dy, precise = e.precise})
	request_redraw(sh)
}

@(private)
digit_of :: proc "contextless" (code: u16) -> int {
	keys := [9]u16 {
		window.KEY_1, window.KEY_2, window.KEY_3, window.KEY_4, window.KEY_5,
		window.KEY_6, window.KEY_7, window.KEY_8, window.KEY_9,
	}
	for key, i in keys {
		if key == code {return i}
	}
	return -1
}

@(private)
shortcut_letter :: proc(e: window.Key, has_window: bool) -> (rune, bool) {
	if e.event != nil {return ime.command_key(e.event)}
	// Windowless callers supply positions without a native event.
	if has_window {return 0, false}
	switch e.key_code {
	case window.KEY_R: return 'r', true
	case window.KEY_W: return 'w', true
	case window.KEY_Q: return 'q', true
	}
	return 0, false
}

// True when the key was used.
shell_key :: proc(sh: ^Shell, e: window.Key) -> bool {
	_ = shell_selection(sh)
	if e.kind != .Down {return false}
	command := .Command in e.modifiers && .Control not_in e.modifiers && .Option not_in e.modifiers
	if command {
		if i := digit_of(e.key_code); i >= 0 {
			if i < sh.count {
				set_active(sh, i)
				request_redraw(sh)
				return true
			}
		} else if letter, ok := shortcut_letter(e, sh.win != nil); ok {
			switch letter {
			case 'r':
				refresh_sources(sh)
				return true
			case 'w':
				if sh.win != nil {_ = window.perform_close(sh.win)}
				return true
			case 'q':
				sh.intents.quit = true
				return true
			}
		}
	}
	if !shell_current(sh) {return false}
	used := send_event(sh, sh.active, {kind = .Key, key = e.key_code, modifiers = e.modifiers, repeat = e.is_repeat})
	request_redraw(sh)
	return used
}

@(private)
shell_of :: proc(user: rawptr) -> ^Shell {
	return (^Shell)((^paint.Host)(user).user)
}

@(private)
hook_pointer :: proc(w: ^window.Window, user: rawptr, event: window.Pointer) {
	shell_pointer(shell_of(user), event)
}

@(private)
hook_scroll :: proc(w: ^window.Window, user: rawptr, event: window.Scroll) {
	shell_scroll(shell_of(user), event)
}

@(private)
hook_key :: proc(w: ^window.Window, user: rawptr, event: window.Key) -> bool {
	return shell_key(shell_of(user), event)
}

@(private)
hook_focus :: proc(w: ^window.Window, user: rawptr, active: bool) {
	sh := shell_of(user)
	if active {
		ui.activate(&sh.scene)
		return
	}
	ui.deliver(&sh.scene, ui.deactivate(&sh.scene), effect_sink, sh)
	sh.pressed = ui.NO_ID
}

@(private)
hook_resize :: proc(w: ^window.Window, user: rawptr, metrics: window.Metrics) {
	sh := shell_of(user)
	sh.dirty = true
	request_redraw(sh)
}

@(private)
hook_visibility :: proc(w: ^window.Window, user: rawptr, visibility: window.Visibility) {
	sh := shell_of(user)
	switch visibility {
	case .Visible:
		appmodel.hub_set_visible(sh.model.hub, true)
		sh.dirty = true
		request_redraw(sh)
	case .Covered:
		appmodel.hub_set_visible(sh.model.hub, false)
	case .Hidden:
		appmodel.hub_set_visible(sh.model.hub, false)
		hide_active(sh)
	}
}
