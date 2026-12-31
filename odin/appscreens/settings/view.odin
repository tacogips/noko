#+build darwin
// The screen on the main thread. It reads the snapshot, draws what is visible
// and keeps the selection and the confirmation. No IO.
package settings_screen

import "core:fmt"
import "core:mem"

import appshell "../../appshell"
import decide "../../appshell/decide"
import lc "../../localconfig"
import screenfence "../fence"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
HEADER :: f32(64)
@(private)
PROBLEM_HEIGHT :: f32(32)
@(private)
COLORS :: f32(44)
@(private)
COLORS_STACKED :: f32(80) // the color buttons below their label
@(private)
COLORS_WIDTH :: f32(552) // 24, the label up to 200, three buttons (304) and 24
@(private)
FOLDERS :: f32(56)
@(private)
WORKERS :: f32(76)
@(private)
WORKERS_STACKED :: f32(116) // Start below the counts and Enable
@(private)
WORKERS_WIDTH :: f32(448) // 24, counts and Enable (296), 8, Start or Stop (96) and 24
@(private)
TITLE :: f32(36)
@(private)
BAR :: appshell.BAR_HEIGHT
@(private)
ROW :: f32(36)
@(private)
BUTTON :: f32(140)
@(private)
NOTICES :: f32(40) // the ~/.riela lines below the profile, without room beside it
@(private)
NOTICE_WIDTH :: f32(320)
@(private)
PROFILE_WIDTH :: f32(240) // the least left for the profile line beside them

// Profile settings are read from ~/.noko alone. The package commands still read
// the registry file of ~/.riela while ~/.noko has none.
@(private)
LEGACY_SETTINGS :: "~/.riela: its profile settings are ignored."
@(private)
LEGACY_REGISTRIES :: "Registry lookup can still use ~/.riela."

@(private)
KIND_ROW :: u8(1)
@(private)
KIND_COLOR :: u8(2)
@(private)
KIND_WORKERS :: u8(3)
@(private)
KIND_START :: u8(4)
@(private)
KIND_STOP :: u8(5)
@(private)
KIND_USE :: u8(6)
@(private)
KIND_REMOVE :: u8(7)
@(private)
KIND_KEEP :: u8(8)
@(private)
KIND_YES :: u8(9)

@(private)
Screen_State :: struct {
	list:           appshell.List,
	connections: Connections_Scene,
	has:            bool, // a selection, by name
	name:           lc.Profile_Name,
	index:          int, // of the selection in the latest data, -1 none
	indexed:        u64, // the data stamp index is of; -1 then means not listed
	visits:         int, // names compared to find the selection, counted in tests
	confirm:        decide.Confirm,
	purpose:        Confirm_Purpose,
	creation:       Create_View,
	prompt_drawn:   u64, // the subject whose prompt the last build drew
	subject:        lc.Profile_Name, // of the confirmed removal
	// One Use or color change at a time: until its result and a read that ran
	// after it have both arrived.
	write_ticket:   u64, // 0 when none is open
	write_answered: bool, // the result of write_ticket came
	write_verb:     u8,
	write_name:     lc.Profile_Name,
	// One worker command at a time. After Done or Uncertain it stays open until a
	// good read that ran after it: the buttons on screen are still the old ones.
	workers_ticket:   u64, // 0 when none is open
	workers_answered: bool, // it came back Done or Uncertain
	local_ticket: u64,
	local_verb: u8,
	local_ref: Local_Open,
	note:           [160]u8,
	note_n:         int,
}

@(private)
screen_create :: proc(a: mem.Allocator) -> (rawptr, bool) {
	s, err := new(Screen_State, a)
	if err != nil {return nil, false}
	s.index = -1
	return s, true
}

@(private)
screen_destroy :: proc(state: rawptr, a: mem.Allocator) {
	free((^Screen_State)(state), a)
}

@(private)
data_of :: proc(v: ^appshell.View) -> (^Data, bool) {
	return appshell.view_data(v, ID, Data)
}

@(private)
is_selected :: proc(s: ^Screen_State, part: ^Profile_Part, index: int) -> bool {
	when ODIN_TEST {s.visits += 1}
	return part.names[index] == s.name
}

// Names of one stamp are the same names, so the index, or its absence, stands:
// worker and health updates search nothing. Else the old place is tried first.
@(private)
reindex :: proc(s: ^Screen_State, data: ^Data) {
	if !s.has || (data.stamp != 0 && data.stamp == s.indexed) {return}
	s.indexed = data.stamp
	part := &data.profiles
	if s.index >= 0 && s.index < part.count && is_selected(s, part, s.index) {return}
	s.index = -1
	for i in 0 ..< part.count {
		if is_selected(s, part, i) {
			s.index = i
			return
		}
	}
}

@(private)
selected_index :: proc(s: ^Screen_State, part: ^Profile_Part) -> (int, bool) {
	if !s.has || s.index < 0 || s.index >= part.count || part.names[s.index] != s.name {return 0, false}
	return s.index, true
}

// The latest data still lets the profile of this key be removed.
@(private)
is_live :: proc(v: ^appshell.View, key: u64) -> bool {
	data, ok := data_of(v)
	if !ok || data.profiles.state != .Ready {return false}
	index, opened := screenfence.key_open(key, data.stamp, data.profiles.count)
	return opened && index != data.profiles.active
}

@(private)
armed :: proc(s: ^Screen_State) -> bool {
	return s.confirm.phase == .Armed || s.confirm.phase == .Ready
}

@(private)
step :: proc(s: ^Screen_State, e: decide.Confirm_Event) -> (changed: bool, send: bool) {
	next, out := decide.confirm_step(s.confirm, e)
	changed = next != s.confirm
	s.confirm = next
	return changed, out
}

// The line above the worker buttons. The result borrows buf.
@(private)
workers_line :: proc(part: ^Workers_Part, buf: []u8) -> string {
	switch part.fault {
	case .None:
	case .Not_Running: return "noko serve is not running."
	case .Not_Enabled: return "Workers are off. Start noko serve with NOKO_WORKERS_PROFILE set to its profile."
	case .Timeout: return "noko serve does not answer."
	case .Read_Only, .Refused, .Conflict, .Unavailable, .Invalid_Reply: return "noko serve gave an unexpected answer."
	}
	view := part.view
	state: string
	counts: [96]u8
	switch view.phase {
	case .Stopped: state = "Stopped."
	case .Starting: state = fmt.bprintf(counts[:], "Starting: %d of %d ready", view.live, view.count)
	case .Running:
		if view.completed == 1 {
			state = fmt.bprintf(counts[:], "Running: %d of %d ready. Self-check result %d.", view.live, view.count, view.result)
		} else {
			state = fmt.bprintf(counts[:], "Running: %d of %d ready.", view.live, view.count)
		}
	case .Stopping: state = "Stopping…"
	}
	failure: string
	switch view.failure {
	case .None:
	case .Spawn_Failed: failure = " Last start failed: a worker could not be created"
	case .Ready_Timeout: failure = " Last start failed: a worker did not get ready in time"
	case .Unexpected_Exit: failure = " Last start failed: a worker ended by itself"
	}
	grant := "" if part.writable else " Changes need NOKO_WORKERS_WRITE_PROFILE."
	// The header names the profile in use here; noko serve may run another.
	served_buf: [96]u8
	served := ""
	if part.profile_n > 0 {served = fmt.bprintf(served_buf[:], "Serves profile %s. ", string(part.profile[:part.profile_n]))}
	return fmt.bprintf(buf, "%s%s%s%s", served, state, failure, grant)
}

// Which worker buttons exist.
@(private)
Worker_Buttons :: struct {
	settings: bool, // the counts and Enable or Disable
	start:    bool,
	stop:     bool,
}

@(private)
worker_buttons :: proc(part: ^Workers_Part) -> (b: Worker_Buttons) {
	if part.fault != .None || !part.writable {return}
	switch part.view.phase {
	case .Stopped:
		b.settings = true
		b.start = part.view.enabled
	case .Starting, .Running:
		b.stop = true
	case .Stopping:
	}
	return
}

// Too narrow for Start or Stop right of the counts and Enable.
@(private)
action_fits :: proc "contextless" (area: ui.Rect) -> bool {
	return area.width >= WORKERS_WIDTH
}

// Only a narrow section with both the counts and Start needs a second line. An
// open command hides the buttons without moving what is below them.
@(private)
workers_height :: proc(v: ^appshell.View, data: ^Data, has: bool) -> f32 {
	if !has || action_fits(v.area) {return WORKERS}
	buttons := worker_buttons(&data.workers)
	return WORKERS_STACKED if buttons.settings && buttons.start else WORKERS
}

@(private)
workers_key :: proc "contextless" (enabled: bool, count: u8) -> u64 {
	return u64(count) | (8 if enabled else 0)
}

// The ~/.riela lines stand beside the title while the profile line keeps room:
// 24 margin, the profile, 20 between, the lines and 24 margin.
@(private)
notices_beside :: proc "contextless" (area: ui.Rect) -> bool {
	return area.width >= PROFILE_WIDTH + NOTICE_WIDTH + 68
}

// The color buttons stand beside their label while all three fit.
@(private)
colors_beside :: proc "contextless" (area: ui.Rect) -> bool {
	return area.width >= COLORS_WIDTH
}

// Only a section with buttons needs the second line.
@(private)
colors_height :: proc(v: ^appshell.View, data: ^Data, has: bool) -> f32 {
	if has && data.profiles.has_settings && !colors_beside(v.area) {return COLORS_STACKED}
	return COLORS
}

// The title, the profile line and, when they do not fit beside, the two lines.
@(private)
header_of :: proc(v: ^appshell.View, data: ^Data, has: bool) -> f32 {
	if has && data.profiles.legacy && !notices_beside(v.area) {return HEADER + NOTICES}
	return HEADER
}

@(private)
top_of :: proc(v: ^appshell.View, data: ^Data, has: bool) -> f32 {
	top := v.area.top + header_of(v, data, has)
	if has && data.profiles.state == .Refused {
		top += PROBLEM_HEIGHT
	} else if appshell.view_problem(v) != "" {
		top += PROBLEM_HEIGHT
	}
	return top
}

@(private)
list_area :: proc(v: ^appshell.View) -> ui.Rect {
	data, ok := data_of(v)
	top := top_of(v, data, ok) + colors_height(v, data, ok) + FOLDERS + workers_height(v, data, ok) + local_height(data, ok) + TITLE
	return {v.area.left, top, v.area.width, max(v.area.top + v.area.height - BAR - top, 0)}
}

@(private)
BUTTON_PAD :: f32(12)

@(private)
draw_colors :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, top: f32) {
	theme := v.theme
	x := v.area.left + 24
	appshell.frame_label(f, "Web console colors", .Strong, x, top + 27, 180, theme.ink)
	if !data.profiles.has_settings || create_blocks_profiles(s) {return}
	stored := data.profiles.color
	if stored == .Unset {stored = .System}
	Choice :: struct {
		color: lc.Color,
		title: string,
	}
	choices := [3]Choice{{.System, "System"}, {.Light, "Light"}, {.Dark, "Dark"}}
	at := [2]f32{x + 200, top + 6}
	if !colors_beside(v.area) {at = {x, top + 40}}
	for choice, i in choices {
		r := ui.Rect{at.x + f32(i) * 104, at.y, 96, 32}
		chosen := stored == choice.color
		key := screenfence.key_make(data.stamp, int(choice.color))
		appshell.frame_button(f, r, {KIND_COLOR, key}, choice.title, BUTTON_PAD, theme.pill if chosen else theme.subtle, theme.ink_inverse if chosen else theme.ink)
	}
}

@(private)
draw_folders :: proc(v: ^appshell.View, f: ^appshell.Frame, data: ^Data, top: f32) {
	part := &data.profiles
	if !part.has_settings {return}
	theme := v.theme
	x := v.area.left + 24
	width := v.area.width - 48
	text: [160]u8
	Line :: struct {
		title: string,
		view:  ^Folder_View,
	}
	lines := [2]Line{{"Runs folder", &part.runs}, {"Artifacts folder", &part.artifacts}}
	for line, i in lines {
		standard := " (standard)" if line.view.standard else ""
		shown := fmt.bprintf(text[:], "%s  %s%s  %s", line.title, lc.leaf_string(&line.view.leaf), standard, lc.status_name(line.view.status))
		appshell.frame_label(f, shown, .Body, x, top + 22 + f32(i) * 22, width, theme.ink_secondary)
	}
}

@(private)
draw_workers :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, part: ^Workers_Part, top: f32) {
	theme := v.theme
	x := v.area.left + 24
	text: [256]u8
	status := workers_line(part, text[:])
	if data, ok := data_of(v); ok && data.local.enabled {
		stamped: [272]u8
		appshell.frame_label(f, fmt.bprintf(stamped[:], "Serve workers · %s", status), .Body,
			x, top + 22, v.area.width - 48, theme.ink)
	} else {
		appshell.frame_label(f, status, .Body, x, top + 22, v.area.width - 48, theme.ink)
	}
	// A used up stamp names no host.
	if s.workers_ticket != 0 || part.stamp == 0 {return}
	buttons := worker_buttons(part)
	y := top + 34
	if buttons.settings {
		for count in u8(1) ..= 4 {
			digit: [4]u8
			chosen := part.view.count == count
			r := ui.Rect{x + f32(count - 1) * 48, y, 40, 32}
			key := screenfence.key_make(part.stamp, int(workers_key(part.view.enabled, count)))
			appshell.frame_button(f, r, {KIND_WORKERS, key}, fmt.bprintf(digit[:], "%d", count), BUTTON_PAD, theme.pill if chosen else theme.subtle, theme.ink_inverse if chosen else theme.ink)
		}
		enabled := part.view.enabled
		r := ui.Rect{x + 200, y, 96, 32}
		key := screenfence.key_make(part.stamp, int(workers_key(!enabled, part.view.count)))
		appshell.frame_button(f, r, {KIND_WORKERS, key}, "Disable" if enabled else "Enable", BUTTON_PAD, theme.subtle, theme.ink)
	}
	// Right of Enable, else below the counts, or in their place without them.
	r := ui.Rect{x + 304, y, 96, 32}
	if !action_fits(v.area) {r.left, r.top = x, y + 40 if buttons.settings else y}
	plain := screenfence.key_make(part.stamp, 0)
	if buttons.start {appshell.frame_button(f, r, {KIND_START, plain}, "Start", BUTTON_PAD, theme.pill, theme.ink_inverse)}
	if buttons.stop {appshell.frame_button(f, r, {KIND_STOP, plain}, "Stop", BUTTON_PAD, theme.pill, theme.ink_inverse)}
}

@(private)
draw_bar :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	bar := appshell.bar_area(v.area)
	appshell.frame_rect(f, bar, theme.surface)
	right := ui.Rect{bar.left + bar.width - 16 - BUTTON, bar.top + 12, BUTTON, 32}
	left := ui.Rect{right.left - 8 - BUTTON, right.top, BUTTON, 32}
	x := bar.left + 24
	baseline := bar.top + 33
	text: [160]u8
	if draw_create_bar(s, v, f, bar, left, right) {return}
	if armed(s) {
		key := s.confirm.run
		prompt := appshell.Prompt {
			question = fmt.bprintf(text[:], "Remove profile %s? Its settings are no longer reachable.", lc.name_string(&s.subject)),
			yes = "Yes, remove",
			// Exactly where "Remove" was, so a second click keeps the profile.
			keep = "Keep",
			yes_to = {KIND_YES, key},
			keep_to = {KIND_KEEP, key},
		}
		if appshell.frame_confirm(f, theme, bar, prompt) {s.prompt_drawn = key}
		return
	}
	line := string(s.note[:s.note_n])
	appshell.frame_label(f, line, .Body, x, baseline, left.left - x - 16, theme.ink)
	data, ok := data_of(v)
	if !ok || data.profiles.state != .Ready || s.confirm.phase == .Sent || s.creation.ticket != 0 {return}
	index, found := selected_index(s, &data.profiles)
	if !found || index == data.profiles.active {return}
	key := screenfence.key_make(data.stamp, index)
	// The bar of a very narrow window reaches under the sidebar: a button that is
	// not whole inside it is left out.
	if !appshell.frame_push_clip(f, bar) {return}
	if s.write_ticket == 0 {appshell.frame_button(f, left, {KIND_USE, key}, "Use this profile", BUTTON_PAD, theme.pill, theme.ink_inverse)}
	appshell.frame_button(f, right, {KIND_REMOVE, key}, "Remove", BUTTON_PAD, theme.subtle, theme.ink)
	appshell.frame_pop_clip(f)
}

@(private)
draw_row :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect, data: ^Data, index: int) {
	r := appshell.list_row(&s.list, area, ROW, index)
	theme := v.theme
	name := &data.profiles.names[index]
	chosen := s.has && name^ == s.name
	appshell.frame_target(f, r, {KIND_ROW, screenfence.key_make(data.stamp, index)}, theme.subtle if chosen else ui.Color{})
	baseline := r.top + 23
	appshell.frame_label(f, lc.name_string(name), .Body, r.left + 24, baseline, r.width - 160, theme.ink)
	if data.profiles.state == .Ready && index == data.profiles.active {
		appshell.frame_label(f, "in use", .Small, r.left + r.width - 120, baseline, 104, theme.emerald)
	}
}

@(private)
draw_body :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	area := v.area
	x := area.left + 24
	width := area.width - 48
	appshell.frame_label(f, "Settings", .Title, x, area.top + 30, width, theme.ink)
	data, ok := data_of(v)
	problem := appshell.view_problem(v)
	if !ok {
		if problem == "" {problem = "Loading settings…"}
		appshell.frame_label(f, problem, .Body, x, area.top + HEADER + 27, width, theme.ink_secondary)
		return
	}
	part := &data.profiles
	beside := notices_beside(area)
	if part.state != .Refused {
		text: [128]u8
		name := lc.name_string(&part.names[part.active])
		sub := fmt.bprintf(text[:], "Profile %s, revision %d", name, part.settings_revision)
		if !part.has_settings {sub = fmt.bprintf(text[:], "Profile %s", name)}
		room := width - NOTICE_WIDTH - 20 if part.legacy && beside else width
		appshell.frame_label(f, sub, .Small, x, area.top + 50, room, theme.ink_secondary)
	}
	if part.legacy {
		// Beside the title, else below the profile line.
		at := [2]f32{x, area.top + 70}
		room := width
		if beside {
			at = {area.left + area.width - NOTICE_WIDTH - 24, area.top + 30}
			room = NOTICE_WIDTH
		}
		appshell.frame_label(f, LEGACY_SETTINGS, .Small, at.x, at.y, room, theme.ink_secondary)
		appshell.frame_label(f, LEGACY_REGISTRIES, .Small, at.x, at.y + 20, room, theme.ink_secondary)
	}
	header := header_of(v, data, ok)
	if part.state == .Refused {
		appshell.frame_label(f, string(part.problem.text[:part.problem.n]), .Body, x, area.top + header + 21, width, theme.coral)
	} else if problem != "" {
		appshell.frame_label(f, problem, .Body, x, area.top + header + 21, width, theme.coral)
	}
	top := top_of(v, data, ok)
	draw_colors(s, v, f, data, top)
	top += colors_height(v, data, ok)
	draw_folders(v, f, data, top)
	top += FOLDERS
	draw_workers(s, v, f, &data.workers, top)
	top += workers_height(v, data, ok)
	draw_local(s, v, f, data, top)
	top += local_height(data, ok)
	appshell.frame_label(f, "Profiles", .Strong, x, top + 23, width, theme.ink)
	list := list_area(v)
	if s.creation.editor != 0 {
		draw_editor(s, v, f, list)
		return
	}
	if s.confirm.phase == .Idle && create_available(s, v, data) {
		r := ui.Rect{x + 80, top + 2, 76, 30}
		appshell.frame_button(f, r, {KIND_NEW, screenfence.key_make(data.stamp, 0)}, "New", BUTTON_PAD, theme.subtle, theme.ink)
	}
	if part.state != .Refused && appshell.frame_push_clip(f, list) {
		first, end := appshell.list_range(&s.list, list, part.count, ROW)
		for i in first ..< end {
			draw_row(s, v, f, list, data, i)
		}
		appshell.frame_pop_clip(f)
	}
}

@(private)
screen_build :: proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {
	s := (^Screen_State)(state)
	s.prompt_drawn = 0
	if appshell.frame_push_above_bar(f, v.area) {
		if data, ok := data_of(v); ok {
			if s.connections.opened {draw_connections(&s.connections, v, f, data)}
			else {
				draw_body(s, v, f)
				connection_open_draw(s, v, f, data)
			}
		} else {draw_body(s, v, f)}
		appshell.frame_pop_clip(f)
	}
	if !s.connections.opened {draw_bar(s, v, f)}
}

@(private)
set_note :: proc(s: ^Screen_State, text: string) {
	s.creation.note_stamp = 0
	s.note_n = copy(s.note[:], text)
}

@(private)
select_row :: proc(s: ^Screen_State, data: ^Data, index: int) -> bool {
	name := data.profiles.names[index]
	s.indexed = data.stamp
	if s.has && name == s.name {
		s.index = index
		return false
	}
	s.has, s.name, s.index = true, name, index
	s.note_n = 0
	if armed(s) {step(s, {kind = .Back})}
	return true
}

@(private)
post :: proc(s: ^Screen_State, v: ^appshell.View, verb: u8, key: u64) -> (u64, bool) {
	ticket, ok := appshell.view_post(v, verb, key)
	if !ok {set_note(s, "Too many requests are waiting. Try again.")}
	return ticket, ok
}

@(private)
post_workers :: proc(s: ^Screen_State, v: ^appshell.View, verb: u8, key: u64) -> bool {
	if s.workers_ticket != 0 {return false}
	s.note_n = 0
	ticket, ok := post(s, v, verb, key)
	if ok {s.workers_ticket = ticket}
	return true
}

@(private)
confirm_yes :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	// Only the prompt that is on screen now may be answered.
	if s.prompt_drawn != s.confirm.run || !appshell.view_presented(v) {return false}
	key := s.confirm.run
	changed, send := step(s, {kind = .Confirm, live = is_live(v, key)})
	if send {
		ticket, ok := post(s, v, VERB_REMOVE, key)
		if ok {
			step(s, {kind = .Posted, ticket = ticket})
		} else {
			step(s, {kind = .Refused})
		}
	}
	return changed
}

// The worker target exists in the latest data, on the host it names.
@(private)
workers_allowed :: proc(part: ^Workers_Part, t: appshell.Target) -> bool {
	index, ok := screenfence.key_open(t.key, part.stamp, WORKER_INDEXES)
	if !ok {return false}
	buttons := worker_buttons(part)
	switch t.kind {
	case KIND_START: return buttons.start && index == 0
	case KIND_STOP: return buttons.stop && index == 0
	case KIND_WORKERS:
		if !buttons.settings {return false}
		enabled := part.view.enabled
		if u64(index) == workers_key(!enabled, part.view.count) {return true}
		for count in u8(1) ..= 4 {
			if u64(index) == workers_key(enabled, count) {return true}
		}
	}
	return false
}

// Ends the open write once its result came and a read that ran after it reached
// the screen. That read may have failed or found nothing new; a failure or a
// snapshot from before the write ends nothing.
@(private)
settle_write :: proc(s: ^Screen_State, v: ^appshell.View) {
	if s.write_ticket == 0 || !s.write_answered || appshell.view_acted(v) < s.write_ticket {return}
	s.write_ticket, s.write_answered = 0, false
}

// Ends the open worker command once a good read that ran after it reached the
// screen. That read may have found nothing new; a failed one ends nothing.
@(private)
settle_workers :: proc(s: ^Screen_State, v: ^appshell.View) {
	if !s.workers_answered || appshell.view_acted(v) < s.workers_ticket || appshell.view_problem(v) != "" {return}
	s.workers_ticket, s.workers_answered = 0, false
}

@(private)
clicked :: proc(s: ^Screen_State, v: ^appshell.View, t: appshell.Target) -> bool {
	switch t.kind {
	case KIND_BYTE, KIND_ERASE, KIND_CANCEL_DRAFT, KIND_REVIEW:
		return edit_create(s, v, t)
	case KIND_CANCEL_CREATE:
		if s.purpose != .Create || t.key != s.confirm.run {return false}
		return cancel_create(s)
	case KIND_YES_CREATE:
		return confirm_create(s, v, t.key)
	case KIND_WORKERS, KIND_START, KIND_STOP:
	case KIND_LOCAL_START, KIND_LOCAL_STOP, KIND_LOCAL_OPEN:
		return local_click(s, v, t)
	case:
		if create_blocks_profiles(s) {return false}
	}
	if t.kind == KIND_KEEP {
		changed, _ := step(s, {kind = .Back})
		return changed
	}
	if t.kind == KIND_YES {
		if t.key != s.confirm.run {return false}
		return confirm_yes(s, v)
	}
	data, ok := data_of(v)
	if !ok {return false}
	part := &data.profiles
	switch t.kind {
	case KIND_NEW:
		return begin_create(s, v, data, t.key)
	case KIND_ROW:
		index, opened := screenfence.key_open(t.key, data.stamp, part.count)
		if !opened {return false}
		return select_row(s, data, index)
	case KIND_USE, KIND_REMOVE:
		index, found := selected_index(s, part)
		if !found || t.key != screenfence.key_make(data.stamp, index) || !is_live(v, t.key) {return false}
		if t.kind == KIND_REMOVE {
			changed, _ := step(s, {kind = .Arm, run = t.key, live = true})
			if changed {
				s.subject = part.names[index]
				s.note_n = 0
			}
			return changed
		}
		// A second click on the scene that showed Remove must not switch.
		if armed(s) || s.confirm.phase == .Sent || !appshell.view_presented(v) || s.write_ticket != 0 {return false}
		s.note_n = 0
		ticket, posted := post(s, v, VERB_USE, t.key)
		if posted {s.write_ticket, s.write_verb, s.write_name = ticket, VERB_USE, part.names[index]}
		return true
	case KIND_COLOR:
		index, opened := screenfence.key_open(t.key, data.stamp, 4)
		if !opened || index < 1 || !part.has_settings || s.write_ticket != 0 || !appshell.view_presented(v) {return false}
		s.note_n = 0
		ticket, posted := post(s, v, VERB_COLOR, t.key)
		if posted {s.write_ticket, s.write_verb = ticket, VERB_COLOR}
		return true
	case KIND_WORKERS:
		return appshell.view_presented(v) && workers_allowed(&data.workers, t) && post_workers(s, v, VERB_WORKERS, t.key)
	case KIND_START:
		return appshell.view_presented(v) && workers_allowed(&data.workers, t) && post_workers(s, v, VERB_START, t.key)
	case KIND_STOP:
		return appshell.view_presented(v) && workers_allowed(&data.workers, t) && post_workers(s, v, VERB_STOP, t.key)
	}
	return false
}

@(private)
key_down :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	if create_blocks_profiles(s) {
		if e.key == window.KEY_ESCAPE {return cancel_create(s)}
		if s.purpose == .Create && !e.repeat && (e.key == window.KEY_RETURN || e.key == window.KEY_KEYPAD_ENTER) {
			return confirm_create(s, v, s.confirm.run)
		}
		return false
	}
	switch e.key {
	case window.KEY_UP, window.KEY_DOWN:
		data, ok := data_of(v)
		if !ok || data.profiles.state == .Refused {return false}
		part := &data.profiles
		selected: Maybe(int)
		if i, found := selected_index(s, part); found {selected = i}
		modified := e.modifiers & {.Shift, .Control, .Option, .Command} != {}
		next, moved := appshell.list_step(selected, part.count, e.key, modified)
		if !moved {return false}
		changed := select_row(s, data, next)
		revealed := appshell.list_reveal(&s.list, list_area(v), part.count, ROW, next)
		return changed || revealed
	case window.KEY_ESCAPE:
		changed, _ := step(s, {kind = .Back})
		return changed
	case window.KEY_RETURN, window.KEY_KEYPAD_ENTER:
		if e.repeat || s.confirm.phase != .Ready {return false}
		return confirm_yes(s, v)
	}
	return false
}

@(private)
outcome_note :: proc(s: ^Screen_State, verb: u8, code: u8, name: ^lc.Profile_Name) {
	text: [160]u8
	switch code {
	case u8(Code.Done):
		switch verb {
		case VERB_USE: set_note(s, fmt.bprintf(text[:], "Profile %s is in use.", lc.name_string(name)))
		case VERB_REMOVE: set_note(s, fmt.bprintf(text[:], "Removed profile %s.", lc.name_string(name)))
		case VERB_COLOR: set_note(s, "Colors changed.")
		case: s.note_n = 0
		}
	case u8(Code.Stale): set_note(s, "The settings changed. Look again and repeat.")
	case u8(Code.Busy): set_note(s, "The profiles are in use. Try again.")
	case u8(Code.Refused): set_note(s, "This change is not possible.")
	case u8(Code.Uncertain): set_note(s, "The result is not known. Look again.")
	case u8(Code.Conflict): set_note(s, "The workers are starting or stopping. Try again.")
	case u8(Code.Not_Running): set_note(s, "noko serve is not running.")
	case u8(Code.Not_Allowed): set_note(s, "Changes need NOKO_WORKERS_WRITE_PROFILE.")
	case: set_note(s, "The change failed.")
	}
}

@(private)
screen_event :: proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
	s := (^Screen_State)(state)
	if s.connections.opened {
		return connections_event(&s.connections, v, e)
	}
	if e.kind == .Click && e.target.kind == CONNECTIONS_OPEN {
		return connections_event(&s.connections, v, e)
	}
	switch e.kind {
	case .Click:
		return clicked(s, v, e.target)
	case .Scroll:
		if create_blocks_profiles(s) {return false}
		data, ok := data_of(v)
		if !ok {return false}
		return appshell.list_scroll(&s.list, list_area(v), data.profiles.count, ROW, e)
	case .Key:
		return key_down(s, v, e)
	case .Data:
		if data, ok := data_of(v); ok {
			reindex(s, data)
			if s.creation.note_stamp != 0 && s.creation.note_stamp != data.stamp {
				s.creation.note_stamp, s.note_n = 0, 0
			}
			if !draft_live(s, v, data) {cancel_create(s)}
		} else {
			cancel_create(s)
		}
		if s.purpose == .Remove && armed(s) && !is_live(v, s.confirm.run) {step(s, {kind = .Data})}
		settle_create(s, v)
		settle_write(s, v)
		settle_workers(s, v)
		return true
	case .Outcome:
		ticket, code := e.outcome.ticket, e.outcome.code
		if s.local_ticket != 0 && ticket == s.local_ticket {
			if e.outcome.section != v.section {return false}
			if code == u8(Code.Done) && s.local_verb == LOCAL_OPEN {
				_ = appshell.view_open_run(v, s.local_ref.stamp, s.local_ref.run)
			} else if code != u8(Code.Done) {
				outcome_note(s, s.local_verb, code, &s.write_name)
			}
			s.local_ticket, s.local_verb, s.local_ref = 0, 0, {}
		} else if s.creation.ticket != 0 && ticket == s.creation.ticket {
			if e.outcome.section != v.section || e.outcome.key != s.creation.key {return false}
			step(s, {kind = .Outcome, ticket = ticket})
			s.creation.answered, s.creation.code = true, code
			settle_create(s, v)
		} else if s.workers_ticket != 0 && ticket == s.workers_ticket {
			// Only these may have changed the host. The others leave it as drawn.
			if code == u8(Code.Done) || code == u8(Code.Uncertain) {
				s.workers_answered = true
				settle_workers(s, v)
			} else {
				s.workers_ticket = 0
			}
			outcome_note(s, VERB_WORKERS, code, &s.write_name)
		} else if s.write_ticket != 0 && ticket == s.write_ticket {
			s.write_answered = true
			outcome_note(s, s.write_verb, code, &s.write_name)
			settle_write(s, v)
		} else {
			changed, _ := step(s, {kind = .Outcome, ticket = ticket})
			if changed {outcome_note(s, VERB_REMOVE, code, &s.subject)}
		}
		return true
	case .Shown:
		if s.prompt_drawn != 0 {step(s, {kind = .Shown, run = s.prompt_drawn})}
		return false
	case .Hidden:
		if cancel_create(s) {return true}
		changed, _ := step(s, {kind = .Back})
		return changed
	case .Open_Key:
		return false
	}
	return false
}
