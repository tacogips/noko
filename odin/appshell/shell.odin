#+build darwin
package appshell

import "core:fmt"
import "core:mem"

import appmodel "../appmodel"
import appservice "../appservice"
import decide "decide"
import paint "../../vendor/emaki/odin/gekko/scene_paint"
import status_item "../../vendor/emaki/odin/gekko/status_item"
import ui "../../vendor/emaki/odin/gekko/ui"
import window "../../vendor/emaki/odin/gekko/window"

@(private)
SIDEBAR :: f32(200)
@(private)
ITEM :: f32(36)
@(private)
KIND_SECTION :: u8(0xF0)
@(private)
KIND_THEME :: u8(0xF1)
@(private)
MAX_MENU_EVENTS :: 64

// What the shell needs from the desktop. Production binds native_desk; checks
// use their own.
Desk :: struct {
	choose_file: proc(user: rawptr, purpose: File_Purpose, a: mem.Allocator) -> (string, bool),
	connection_input: proc(rawptr, ^window.Window, []Connection_Field) -> bool,
	passkey: Passkey_Desk,
	user:   rawptr,
	attach: proc(user: rawptr, spec: status_item.Spec) -> (status_item.Handle, bool),
	update: proc(user: rawptr, h: status_item.Handle, spec: status_item.Spec) -> bool,
	detach: proc(user: rawptr, h: status_item.Handle),
	poll:   proc(user: rawptr, h: status_item.Handle) -> (id: u64, ok: bool),
	pump:   proc(user: rawptr, wait_ms: int) -> bool, // wait_ms is at least 1
	run:    proc(user: rawptr, turn: proc(window.Resident_Event, rawptr) -> window.Resident_Request, data: rawptr) -> window.Result,
	// Why the last pump that returned false did so. May be nil.
	pump_error: proc(user: rawptr) -> status_item.Result,
	author_folder: proc(user: rawptr, a: mem.Allocator) -> (string, bool),
	author_panel: proc(user: rawptr, request: Author_Panel, a: mem.Allocator) -> (string, bool),
	config: window.Config, // title, size and activation; copied for each open
}

// A failure of the desktop side, which no window result carries.
@(private)
Desk_Operation :: enum u8 {
	None,
	Pump, // the desktop events cannot be served: the app quits
	Painter, // no window could be prepared; a later open that works clears it
}

@(private)
Desk_Failure :: struct {
	operation: Desk_Operation,
	pump:      status_item.Result, // Pump
	painter:   paint.Error, // Painter
}

// Heap allocated and never moved: the window hooks hold the address of host and
// of the shell.
Shell :: struct {
	allocator:     mem.Allocator,
	screens:       [MAX_SCREENS]Screen,
	states:        [MAX_SCREENS]rawptr,
	count:         int,
	model:         appmodel.Model,
	desk:          Desk,
	theme:         Theme,
	active:        int,
	win:           ^window.Window, // lifetime: set by on_init, cleared by on_close
	owner:          ^appservice.Desktop_Owner, // lifetime: host owns through shutdown
	continue_run:   proc(user: rawptr) -> bool,
	continue_user:  rawptr,
	stopping:       bool,
	selection:      appmodel.Desktop_Stamp,
	passkey_ticket: u64, // owned by the active screen, main thread only
	painter:       paint.Painter,
	host:          paint.Host, // lifetime: lives in the shell from Open until Ended
	scene:         ui.Window,
	frame:         Frame,
	generation:    u64,
	dirty:         bool,
	shown_pending: bool,
	content_valid: bool,
	refused:       appmodel.Sections, // view_post failed and no frame was asked for it yet
	width, height: f64,
	pressed:       ui.ID,
	intents:       decide.Intents,
	handle:        status_item.Handle,
	attached:      bool,
	candidate:     Menu,
	published:     Menu,
	menu_stale:    bool, // a contributor changed: build the candidate again
	menu_unsent:   bool, // the candidate differs from what the desk accepted
	spec:          Menu_Spec,
	failure:       window.Failure, // shown in the menu until the next open
	last_result:   window.Result,
	desk_failure:  Desk_Failure,
}

// Copies the sources of the screens into out, in section order.
screen_sources :: proc(screens: []Screen, out: ^[MAX_SCREENS]appmodel.Source) -> ([]appmodel.Source, bool) {
	if len(screens) > MAX_SCREENS {return nil, false}
	for screen, i in screens {
		out[i] = screen.source
	}
	return out[:len(screens)], true
}

// The hub's sections must be the screens' sources, in the same order.
shell_create :: proc(screens: []Screen, hub: ^appmodel.Hub, desk: Desk, a: mem.Allocator) -> (^Shell, bool) {
	if len(screens) == 0 || len(screens) > MAX_SCREENS || hub == nil || hub.count != len(screens) {
		return nil, false
	}
	for screen, i in screens {
		if screen.title == "" || screen.create == nil || screen.destroy == nil || screen.build == nil || screen.event == nil {
			return nil, false
		}
		if hub.sources[i].id != screen.source.id {return nil, false}
	}
	sh, err := new(Shell, a)
	if err != nil {return nil, false}
	sh.allocator = a
	sh.desk = desk
	sh.model.hub = hub
	sh.theme = theme_for(false)
	sh.generation = 1
	sh.dirty = true
	sh.width, sh.height = desk.config.width, desk.config.height
	ui.window_init(&sh.scene, a)
	if !frame_init(&sh.frame, a) {
		ui.window_close(&sh.scene)
		free(sh, a)
		return nil, false
	}
	for screen, i in screens {
		state, ok := screen.create(a)
		if !ok {
			shell_destroy(sh)
			return nil, false
		}
		sh.screens[i] = screen
		sh.states[i] = state
		sh.count = i + 1
	}
	return sh, true
}

// After shell_run returned.
shell_destroy :: proc(sh: ^Shell) {
	if sh == nil {return}
	cancel_passkey(sh)
	for i in 0 ..< sh.count {
		sh.screens[i].destroy(sh.states[i], sh.allocator)
	}
	appmodel.model_destroy(&sh.model)
	paint.destroy(&sh.painter)
	frame_destroy(&sh.frame)
	ui.window_close(&sh.scene)
	a := sh.allocator
	free(sh, a)
}

@(private)
view_of :: proc(sh: ^Shell, section: int) -> View {
	return View {
		shell   = sh,
		section = section,
		area    = {SIDEBAR, 0, max(f32(sh.width) - SIDEBAR, 0), max(f32(sh.height), 0)},
		theme   = &sh.theme,
		selection = sh.selection,
		generation = sh.generation,
	}
}

// Only the active screen is drawn, so only its wish to redraw dirties the view.
@(private)
send_event :: proc(sh: ^Shell, section: int, e: Event) -> bool {
	view := view_of(sh, section)
	redraw := sh.screens[section].event(sh.states[section], &view, e)
	if redraw && section == sh.active {sh.dirty = true}
	return redraw
}

@(private)
request_redraw :: proc(sh: ^Shell) {
	if sh.dirty && sh.win != nil {window.request_display(sh.win)}
}

// The content on screen is no longer that of the active section: its captured
// press is cancelled and nothing of it is clickable until a frame is committed.
@(private)
drop_content :: proc(sh: ^Shell) {
	ui.deliver(&sh.scene, ui.input_cancel(&sh.scene), effect_sink, sh)
	sh.pressed = ui.NO_ID
	sh.content_valid = false
	sh.shown_pending = false
}

// Leaving a screen hides its prompt, as hiding the window does.
@(private)
hide_active :: proc(sh: ^Shell) {
	send_event(sh, sh.active, {kind = .Hidden})
	cancel_passkey(sh)
}

@(private)
set_active :: proc(sh: ^Shell, section: int) {
	if section == sh.active || section < 0 || section >= sh.count {return}
	drop_content(sh)
	hide_active(sh)
	sh.active = section
	sh.dirty = true
}

@(private)
chrome :: proc(sh: ^Shell) {
	f := &sh.frame
	theme := &sh.theme
	height := f32(sh.height)
	frame_rect(f, {0, 0, SIDEBAR, height}, theme.surface)
	frame_rect(f, {SIDEBAR - 1, 0, 1, height}, theme.hairline)
	frame_label(f, "Noko", .Title, 20, 30, SIDEBAR - 28, theme.ink)
	for i in 0 ..< sh.count {
		row := ui.Rect{8, 48 + f32(i) * ITEM, SIDEBAR - 16, ITEM - 4}
		color := theme.subtle if i == sh.active else ui.Color{}
		frame_target(f, row, {KIND_SECTION, u64(i)}, color)
		frame_label(f, sh.screens[i].title, .Strong, 20, row.top + 21, SIDEBAR - 40, theme.ink)
	}
	// The section rows come first: the toggle is left out where it would lie on
	// one of them.
	toggle := ui.Rect{8, height - 44, SIDEBAR - 16, ITEM - 4}
	if toggle.top < 44 + f32(sh.count) * ITEM {return}
	frame_target(f, toggle, {KIND_THEME, 0}, ui.Color{})
	frame_label(f, "Theme: Dark" if theme.dark else "Theme: Light", .Body, 20, toggle.top + 21, SIDEBAR - 40, theme.ink_secondary)
}

@(private)
effect_sink :: proc(user: rawptr, w: ^ui.Window, e: ui.Effect) {
	sh := (^Shell)(user)
	if e.kind == .Cancel && e.id == sh.pressed {sh.pressed = ui.NO_ID}
}

// Builds the scene when it is dirty or the size changed. A failed build draws
// the earlier scene without labels, takes no click on its content and stays
// dirty.
@(private)
shell_build :: proc(sh: ^Shell, width, height: f64) {
	if !sh.dirty && width == sh.width && height == sh.height {return}
	sh.width, sh.height = width, height
	sh.dirty = true
	viewport := ui.Rect{0, 0, f32(width), f32(height)}
	if ui.begin_frame(&sh.scene, viewport) != .None {
		sh.frame.label_count = 0
		drop_content(sh)
		return
	}
	frame_reset(&sh.frame, &sh.scene, viewport)
	chrome(sh)
	view := view_of(sh, sh.active)
	if frame_push_clip(&sh.frame, view.area) {
		sh.screens[sh.active].build(sh.states[sh.active], &view, &sh.frame)
		frame_pop_clip(&sh.frame)
	}
	effects, err := ui.commit_frame(&sh.scene)
	if err != .None {
		sh.frame.label_count = 0
		drop_content(sh)
		return
	}
	ui.deliver(&sh.scene, effects, effect_sink, sh)
	sh.generation += 1
	sh.dirty = false
	sh.content_valid = true
	sh.shown_pending = true
}

// A frame with the current build was drawn.
@(private)
shell_shown :: proc(sh: ^Shell) {
	if !sh.shown_pending {return}
	sh.shown_pending = false
	// The screen asks again now; a refusal puts the section back.
	sh.refused -= {sh.active}
	send_event(sh, sh.active, {kind = .Shown})
}

@(private)
paint_scene :: proc(sh: ^Shell, width, height, scale: f64) -> paint.Scene {
	return paint.Scene {
		scene      = &sh.scene,
		generation = sh.generation,
		width      = width,
		height     = height,
		scale      = scale,
		clear      = sh.theme.canvas,
		labels     = sh.frame.labels[:sh.frame.label_count],
	}
}

@(private)
on_draw :: proc(host: ^paint.Host, w: ^window.Window, frame: window.Frame) -> bool {
	sh := (^Shell)(host.user)
	_ = shell_selection(sh)
	m := frame.metrics
	shell_build(sh, m.width, m.height)
	if paint.draw(host.painter, frame, paint_scene(sh, m.width, m.height, m.scale)) != .None {return false}
	shell_shown(sh)
	return true
}

@(private)
on_init :: proc(host: ^paint.Host, w: ^window.Window) -> bool {
	sh := (^Shell)(host.user)
	sh.win = w
	sh.dirty = true
	appmodel.hub_set_visible(sh.model.hub, true)
	return true
}

@(private)
on_close :: proc(host: ^paint.Host, w: ^window.Window, reason: window.Reason) {
	sh := (^Shell)(host.user)
	sh.win = nil
	appmodel.hub_set_visible(sh.model.hub, false)
	hide_active(sh)
}

// The same drawing the window does, without a window.
shell_capture :: proc(sh: ^Shell, width, height, scale: f64) -> (paint.Pixels, paint.Error) {
	shell_build(sh, width, height)
	painter: paint.Painter
	if err := paint.init(&painter, {max_quads = MAX_QUADS, max_labels = MAX_LABELS}, sh.allocator); err != .None {
		return {}, err
	}
	defer paint.destroy(&painter)
	pixels, err := paint.capture(&painter, paint_scene(sh, width, height, scale))
	if err == .None {shell_shown(sh)}
	return pixels, err
}

@(private)
menu_build :: proc(sh: ^Shell, m: ^Menu) {
	m^ = {}
	for i in 0 ..< sh.count {
		screen := &sh.screens[i]
		if screen.menu == nil {continue}
		m.screen, m.taken = i, 0
		view := view_of(sh, i)
		screen.menu(sh.states[i], &view, m)
	}
	title: string
	switch {
	case m.partial: title = fmt.bprintf(m.title[:], "Noko %d+", m.badge)
	case m.badge > 0: title = fmt.bprintf(m.title[:], "Noko %d", m.badge)
	case: title = fmt.bprint(m.title[:], "Noko")
	}
	m.title_n = len(title)
	if sh.failure != .None {
		m.failure_n = len(fmt.bprintf(m.failure[:], "The window stopped: %v", sh.failure))
	}
}

// Publishes the menu when its values changed. It is built only after a
// contributor changed; a refused update is sent again without a build.
@(private)
menu_publish :: proc(sh: ^Shell) {
	if sh.menu_stale {
		sh.menu_stale = false
		menu_build(sh, &sh.candidate)
		sh.menu_unsent = sh.candidate != sh.published
	}
	if !sh.attached || !sh.menu_unsent {return}
	spec := menu_spec(&sh.candidate, &sh.spec)
	if sh.desk.update(sh.desk.user, sh.handle, spec) {
		sh.published = sh.candidate
		sh.menu_unsent = false
	}
}

@(private)
set_failure :: proc(sh: ^Shell, failure: window.Failure) {
	if sh.failure == failure {return}
	sh.failure = failure
	sh.menu_stale = true
}

// The result of a run that ended without a window failure but with a desktop one.
@(private)
desk_result :: proc(out: ^window.Result, f: Desk_Failure) {
	text: string
	switch f.operation {
	case .None:
		return
	case .Pump:
		out.failure = .Loop_Exited
		text = fmt.bprintf(out.diag[:], "status item pump: %v", f.pump)
	case .Painter:
		out.failure = .Allocation if f.painter == .Allocation else .Renderer
		text = fmt.bprintf(out.diag[:], "painter: %v", f.painter)
	}
	out.diag_len = len(text)
}

@(private)
refresh_sources :: proc(sh: ^Shell) {
	screen := &sh.screens[sh.active]
	if screen.refresh != nil {
		view := view_of(sh, sh.active)
		screen.refresh(sh.states[sh.active], &view)
		drop_content(sh)
		sh.dirty = true
	}
	appmodel.hub_refresh(sh.model.hub)
	request_redraw(sh)
}

@(private)
menu_choose :: proc(sh: ^Shell, id: u64) {
	switch id {
	case ID_OPEN:
		sh.intents.open = true
	case ID_REFRESH:
		refresh_sources(sh)
	case ID_QUIT:
		sh.intents.quit = true
	case:
		if id < ID_ROWS || id - ID_ROWS >= u64(sh.published.count) {return}
		row := sh.published.rows[id - ID_ROWS]
		set_active(sh, row.section)
		send_event(sh, row.section, {kind = .Open_Key, open = row.key})
		sh.dirty = true
		sh.intents.open = true
	}
}

// Bind before shell_run. The host retains user through the last resident turn.
shell_bind_stop :: proc(sh: ^Shell, user: rawptr, keep_running: proc(user: rawptr) -> bool) {
	sh.continue_user, sh.continue_run = user, keep_running
}

@(private)
shell_must_stop :: proc(sh: ^Shell) -> bool {
	if sh.continue_run == nil {return false}
	if sh.stopping {return true}
	if sh.continue_run(sh.continue_user) {return false}
	shell_stop(sh)
	return true
}

@(private)
shell_stop :: proc(sh: ^Shell) {
	sh.stopping = true
	sh.intents = {}
	appservice.desktop_owner_stop(sh.owner)
	hide_passkey(sh)
}

// Runs the status item and the window until quit or external stop.
shell_run :: proc(sh: ^Shell) -> window.Result {
	if shell_must_stop(sh) {return {}}
	sh.intents.open = true
	sh.desk_failure = {}
	menu_build(sh, &sh.candidate)
	spec := menu_spec(&sh.candidate, &sh.spec)
	handle, ok := sh.desk.attach(sh.desk.user, spec)
	if !ok {return {failure = .Init_Rejected}}
	sh.handle, sh.attached = handle, true
	appservice.desktop_owner_attached(sh.owner, true)
	sh.published = sh.candidate
	sh.menu_stale, sh.menu_unsent = false, false
	result := sh.desk.run(sh.desk.user, shell_turn, sh)
	appservice.desktop_owner_attached(sh.owner, false)
	hide_passkey(sh)
	sh.desk.detach(sh.desk.user, handle)
	sh.attached = false
	if result.failure == .None && sh.last_result.failure != .None {return sh.last_result}
	if result.failure == .None {desk_result(&result, sh.desk_failure)}
	return result
}

@(private)
hide_passkey :: proc(sh: ^Shell) {
	if sh.passkey_ticket != 0 {hide_active(sh)}
}

@(private)
decide_phase :: proc "contextless" (phase: window.Resident_Phase) -> decide.Phase {
	switch phase {
	case .Idle: return .Idle
	case .Live: return .Live
	case .Draining: return .Draining
	case .Ended: return .Ended
	}
	return .Ended
}

@(private)
open_request :: proc(sh: ^Shell) -> window.Resident_Request {
	paint.destroy(&sh.painter)
	if err := paint.init(&sh.painter, {max_quads = MAX_QUADS, max_labels = MAX_LABELS}, sh.allocator); err != .None {
		set_failure(sh, .Allocation)
		if sh.desk_failure.operation != .Pump {sh.desk_failure = {operation = .Painter, painter = err}}
		return {action = .Wait}
	}
	set_failure(sh, .None)
	if sh.desk_failure.operation == .Painter {sh.desk_failure = {}}
	sh.host = paint.Host {
		painter  = &sh.painter,
		user     = sh,
		on_init  = on_init,
		on_close = on_close,
		draw     = on_draw,
	}
	hooks := paint.hooks()
	hooks.pointer = hook_pointer
	hooks.scroll = hook_scroll
	hooks.key = hook_key
	hooks.focus = hook_focus
	hooks.resize = hook_resize
	hooks.visibility = hook_visibility
	sh.dirty = true
	return {action = .Open, config = sh.desk.config, hooks = hooks, user = &sh.host}
}

// The turn of run_resident. user is the shell.
shell_turn :: proc(event: window.Resident_Event, user: rawptr) -> window.Resident_Request {
	sh := (^Shell)(user)
	phase := decide_phase(event.phase)
	_ = shell_selection(sh)
	if phase == .Ended {
		hide_passkey(sh)
		sh.last_result = event.result
		if event.result.failure != .None {set_failure(sh, event.result.failure)}
		// A drain timeout leaves the frame resources to the retained session.
		if event.result.failure != .Drain_Timeout {paint.destroy(&sh.painter)}
		sh.win = nil
		sh.pressed = ui.NO_ID
		appmodel.hub_set_visible(sh.model.hub, false)
	} else {
		if shell_must_stop(sh) {return {action = .Quit}}
		wait := 500
		switch phase {
		case .Idle: wait = 500
		case .Live: wait = 50
		case .Draining: wait = 10
		case .Ended:
		}
		if sh.intents != {} {wait = 1}
		if !sh.desk.pump(sh.desk.user, wait) {
			if sh.desk_failure.operation != .Pump {
				sh.desk_failure = {operation = .Pump}
				if sh.desk.pump_error != nil {sh.desk_failure.pump = sh.desk.pump_error(sh.desk.user)}
			}
			sh.intents.quit = true
		}
	}
	if shell_must_stop(sh) {return {action = .Quit}}
	_ = shell_selection(sh)
	if sh.attached {
		for _ in 0 ..< MAX_MENU_EVENTS {
			id, ok := sh.desk.poll(sh.desk.user, sh.handle)
			if !ok {break}
			menu_choose(sh, id)
		}
		appservice.desktop_owner_deliver(sh.owner, sh, accept_open)
	}
	changed := appmodel.model_take(&sh.model)
	for i in 0 ..< sh.count {
		if i in changed {
			send_event(sh, i, {kind = .Data})
			if i == sh.active || sh.screens[i].source.id == sh.screens[sh.active].uses {sh.dirty = true}
			if sh.screens[i].menu != nil {sh.menu_stale = true}
		}
	}
	freed := false
	for {
		outcome, ok := appmodel.model_outcome(&sh.model)
		if !ok {break}
		freed = true
		if outcome.section >= 0 && outcome.section < sh.count &&
		   (outcome.desktop.key == {} || outcome.selection == sh.selection && shell_current(sh)) {
			send_event(sh, outcome.section, {kind = .Outcome, outcome = outcome})
			if outcome.section == sh.active {sh.dirty = true}
		}
	}
	// Room in the queue again: the frame's Shown lets the active screen retry what
	// was refused. Nothing else is drawn for another screen's result.
	if freed && sh.active in sh.refused {
		sh.refused -= {sh.active}
		sh.dirty = true
	}
	menu_publish(sh)
	act, left := decide.decide_turn(phase, sh.intents)
	sh.intents = left
	if phase == .Live {
		// The provider result is independent of snapshot and paint changes.
		if act != .Close && act != .Quit {deliver_passkey(sh)}
		request_redraw(sh)
	}
	switch act {
	case .Wait:
	case .Open:
		return open_request(sh)
	case .Focus:
		if sh.win != nil {_ = window.request_focus(sh.win)}
	case .Close:
		hide_passkey(sh)
		return {action = .Close}
	case .Quit:
		shell_stop(sh)
		return {action = .Quit}
	}
	return {action = .Wait}
}
