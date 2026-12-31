#+build darwin
// The screen on the main thread. It reads the snapshot, draws what is visible
// and keeps the selection, the confirmation and the detail request. No IO.
package instances_screen

import "core:fmt"
import "core:mem"

import appshell "../../appshell"
import appmodel "../../appmodel"
import decide "../../appshell/decide"
import execution "../../instanceexecution"
import instances "../../instances"
import screenfence "../fence"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
HEADER :: f32(64)
@(private)
PROBLEM_HEIGHT :: f32(32)
@(private)
PANEL :: f32(176)
@(private)
BAR :: appshell.BAR_HEIGHT
@(private)
ROW :: f32(44)
@(private)
BUTTON :: f32(140)

@(private)
KIND_ROW :: u8(1)
@(private)
KIND_REMOVE :: u8(2)
@(private)
KIND_STOP :: u8(3)
@(private)
KIND_KEEP :: u8(4)
@(private)
KIND_YES :: u8(5)

// Marks the subject of a stop, which is a stop key; a row key is below 1<<56.
@(private)
STOP_SUBJECT :: u64(1) << 62

@(private)
Screen_State :: struct {
	list:         appshell.List,
	has:          bool, // a selection, by scope and identity so new rows do not move it
	scope:        instances.Scope,
	identity:     instances.Text,
	index:        int, // of the selection in the latest data, -1 none
	indexed:      u64, // the list stamp index is of; -1 then means not listed
	visits:       int, // rows compared to find the selection, counted in tests
	ask:          screenfence.Ask,
	ask_refused:  bool, // the hub had no room for the detail request
	confirm:      decide.Confirm,
	prompt_drawn: u64, // the subject whose prompt the last build drew
	name:         instances.Text, // label of the confirmed subject, or its identity
	session:      u64, // of the confirmed stop
	note:         [256]u8,
	note_n:       int,
	desktop:      Desktop_View,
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

// The index of the selection, only while the data still has it there.
@(private)
selected_index :: proc(s: ^Screen_State, data: ^Data) -> (int, bool) {
	if !s.has || s.index < 0 || s.index >= len(data.rows) {return 0, false}
	row := &data.rows[s.index]
	if row.scope != s.scope || row.identity != s.identity {return 0, false}
	return s.index, true
}

@(private)
is_selected :: proc(s: ^Screen_State, data: ^Data, index: int) -> bool {
	when ODIN_TEST {s.visits += 1}
	row := &data.rows[index]
	return row.scope == s.scope && row.identity == s.identity
}

// Rows of one stamp are the same rows, so the index, or its absence, stands.
// Else the old place is tried before the list is searched.
@(private)
reindex :: proc(s: ^Screen_State, data: ^Data) {
	if !s.has || data.stamp == s.indexed {return}
	s.indexed = data.stamp
	if s.index >= 0 && s.index < len(data.rows) && is_selected(s, data, s.index) {return}
	s.index = -1
	for i in 0 ..< len(data.rows) {
		if is_selected(s, data, i) {
			s.index = i
			return
		}
	}
}

// The data has the details of the selection.
@(private)
detailed :: proc(s: ^Screen_State, data: ^Data) -> bool {
	return s.has && data.detail.present && data.detail.scope == s.scope && data.detail.identity == s.identity
}

@(private)
newest_active :: proc(detail: ^Detail) -> bool {
	return detail.run_count > 0 && execution.active(detail.runs[0].phase)
}

// The latest data still allows the change that subject names.
@(private)
is_live :: proc(v: ^appshell.View, subject: u64) -> bool {
	data, ok := data_of(v)
	if !ok || !data.detail.present {return false}
	if subject & STOP_SUBJECT != 0 {
		return data.stop != 0 && data.stop == subject & ~STOP_SUBJECT && newest_active(&data.detail)
	}
	index, opened := screenfence.key_open(subject, data.stamp, len(data.rows))
	if !opened {return false}
	row := &data.rows[index]
	return data.detail.scope == row.scope && data.detail.identity == row.identity && !newest_active(&data.detail)
}

@(private)
armed :: proc(s: ^Screen_State) -> bool {
	return s.confirm.phase == .Armed || s.confirm.phase == .Ready
}

// True when the confirmation changed.
@(private)
step :: proc(s: ^Screen_State, e: decide.Confirm_Event) -> (changed: bool, send: bool) {
	next, out := decide.confirm_step(s.confirm, e)
	changed = next != s.confirm
	s.confirm = next
	return changed, out
}

// Asks the reader for the details of the selection when the rules say so.
@(private)
need :: proc(s: ^Screen_State, v: ^appshell.View) {
	s.ask_refused = false
	data, ok := data_of(v)
	if !ok {return}
	index, found := selected_index(s, data)
	if !found {return}
	key := screenfence.key_make(data.stamp, index)
	next, post := screenfence.ask_step(s.ask, {kind = .Need, key = key, shown = detailed(s, data)})
	s.ask = next
	if !post {return}
	ticket, posted := appshell.view_post(v, VERB_SHOW, key)
	if posted {
		s.ask, _ = screenfence.ask_step(s.ask, {kind = .Posted, key = key, ticket = ticket})
	} else {
		s.ask_refused = true
	}
}

@(private)
list_top :: proc(v: ^appshell.View) -> f32 {
	top := HEADER
	if appshell.view_problem(v) != "" {top += PROBLEM_HEIGHT}
	return top
}

@(private)
list_area :: proc(v: ^appshell.View) -> ui.Rect {
	top := list_top(v)
	return {v.area.left, v.area.top + top, v.area.width, max(v.area.height - top - PANEL - BAR, 0)}
}

@(private)
scope_title :: proc "contextless" (scope: instances.Scope) -> string {
	return "user" if scope == .User else "project"
}

@(private)
title_of :: proc(row: ^Row) -> string {
	if row.name.n > 0 {return instances.text_string(&row.name)}
	return instances.text_string(&row.identity)
}

@(private)
draw_row :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect, data: ^Data, index: int) {
	r := appshell.list_row(&s.list, area, ROW, index)
	theme := v.theme
	row := &data.rows[index]
	chosen := s.has && row.scope == s.scope && row.identity == s.identity
	color := theme.subtle if chosen else ui.Color{}
	appshell.frame_target(f, r, {KIND_ROW, screenfence.key_make(data.stamp, index)}, color)
	baseline := r.top + 27
	appshell.frame_label(f, title_of(row), .Strong, r.left + 24, baseline, r.width - 24 - 480, theme.ink)
	appshell.frame_label(f, instances.text_string(&row.workflow), .Body, r.left + r.width - 448, baseline, 208, theme.ink)
	appshell.frame_label(f, scope_title(row.scope), .Small, r.left + r.width - 224, baseline, 80, theme.ink_secondary)
	text: [48]u8
	appshell.frame_label(f, fmt.bprintf(text[:], "revision %d", row.revision), .Small, r.left + r.width - 128, baseline, 112, theme.ink_secondary)
}

// Only the space below the header and the problem line, and above the bar.
@(private)
panel_area :: proc(v: ^appshell.View) -> ui.Rect {
	top := max(v.area.height - BAR - PANEL, list_top(v))
	return {v.area.left, v.area.top + top, v.area.width, max(v.area.height - BAR - top, 0)}
}

@(private)
draw_panel :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data) {
	panel := panel_area(v)
	if panel.height <= 0 || !appshell.frame_push_clip(f, panel) {return}
	if desktop_visible(s, data) {draw_desktop_detail(s, v, f, data, panel)} else {draw_detail(s, v, f, data, panel)}
	appshell.frame_pop_clip(f)
}

@(private)
draw_detail :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, panel: ui.Rect) {
	theme := v.theme
	x := panel.left + 24
	width := panel.width - 48
	appshell.frame_rect(f, {panel.left, panel.top, panel.width, 1}, theme.hairline)
	index, found := selected_index(s, data)
	if !found {return}
	if !detailed(s, data) {
		appshell.frame_label(f, "Loading…", .Body, x, panel.top + 22, width, theme.ink_secondary)
		return
	}
	detail := &data.detail
	text: [MAX_NAMES_BYTES + 64]u8
	row := &data.rows[index]
	title := fmt.bprintf(text[:], "%s runs %s", instances.text_string(&detail.identity), instances.text_string(&row.workflow))
	appshell.frame_label(f, title, .Strong, x, panel.top + 22, width, theme.ink)
	y := panel.top + 40
	Part :: struct {
		label: string,
		names: ^Names,
	}
	parts := [3]Part{{"Environment", &detail.environment}, {"Variables", &detail.variables}, {"Node settings", &detail.nodes}}
	for part in parts {
		if part.names.count == 0 {continue}
		line := fmt.bprintf(text[:], "%s: %s", part.label, string(part.names.text[:part.names.n]))
		appshell.frame_label(f, line, .Small, x, y, width, theme.ink_secondary)
		y += 16
	}
	y = panel.top + 92
	if detail.run_count == 0 {
		appshell.frame_label(f, "No runs yet.", .Small, x, y, width, theme.ink_secondary)
	}
	for run in detail.runs[:detail.run_count] {
		line := fmt.bprintf(text[:], "Run %d  %s", run.session, execution.phase_names[run.phase])
		appshell.frame_label(f, line, .Small, x, y, width, theme.ink)
		y += 16
	}
}

@(private)
draw_bar :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	bar := appshell.bar_area(v.area)
	appshell.frame_rect(f, bar, theme.surface)
	right := ui.Rect{bar.left + bar.width - 16 - BUTTON, bar.top + 12, BUTTON, 32}
	x := bar.left + 24
	baseline := bar.top + 33
	// The longest removal question: scope, a label and an identity.
	text: [2 * instances.TEXT_BYTES + 64]u8
	if armed(s) {
		stopping := s.confirm.run & STOP_SUBJECT != 0
		key := s.confirm.run & appshell.MAX_TARGET_KEY
		question: string
		if stopping {
			question = fmt.bprintf(text[:], "Stop run %d of %s?", s.session, instances.text_string(&s.name))
		} else if name, identity := instances.text_string(&s.name), instances.text_string(&s.identity); name != identity {
			question = fmt.bprintf(text[:], "Remove %s instance \"%s\" (%s)?", scope_title(s.scope), name, identity)
		} else {
			// Selecting another instance withdraws the prompt: the selection is the subject.
			question = fmt.bprintf(text[:], "Remove %s instance %s?", scope_title(s.scope), identity)
		}
		prompt := appshell.Prompt {
			question = question,
			yes = "Yes, stop" if stopping else "Yes, remove",
			// Exactly where the first button was, so a second click keeps.
			keep = "Keep",
			yes_to = {KIND_YES, key},
			keep_to = {KIND_KEEP, key},
		}
		// The whole subject, with the stop tag the target key leaves out.
		if appshell.frame_confirm(f, theme, bar, prompt) {s.prompt_drawn = s.confirm.run}
		return
	}
	data, ok := data_of(v)
	line := string(s.note[:s.note_n])
	if ok && desktop_visible(s, data) && data.desktop.problem.n != 0 && s.desktop.ticket == 0 {
		line = appmodel.problem_text(&data.desktop.problem)
	}
	if s.note_n == 0 && s.confirm.phase == .Sent {
		line = "Working…"
	}
	appshell.frame_label(f, line, .Body, x, baseline, right.left - x - 16, theme.ink)
	if !ok || s.confirm.phase == .Sent || !detailed(s, data) {return}
	index, found := selected_index(s, data)
	if !found {return}
	if desktop_visible(s, data) && data.desktop.active {return}
	if !desktop_visible(s, data) && newest_active(&data.detail) {
		if data.stop != 0 {
			_ = appshell.frame_button(f, right, {KIND_STOP, data.stop}, "Stop run", 16, theme.pill, theme.ink_inverse)
		}
		return
	}
	_ = appshell.frame_button(f, right, {KIND_REMOVE, screenfence.key_make(data.stamp, index)}, "Remove", 16, theme.pill, theme.ink_inverse)
}

@(private)
draw_body :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	area := v.area
	x := area.left + 24
	width := area.width - 48
	appshell.frame_label(f, "Instances", .Title, x, area.top + 30, width, theme.ink)
	data, ok := data_of(v)
	problem := appshell.view_problem(v)
	list := list_area(v)
	if ok {
		sub: [192]u8
		text := fmt.bprintf(sub[:], "Profile %s, %d instances", instances.text_string(&data.profile), len(data.rows))
		appshell.frame_label(f, text, .Small, x, area.top + 50, width, theme.ink_secondary)
	}
	if problem != "" {
		appshell.frame_label(f, problem, .Body, x, area.top + HEADER + 21, width, theme.coral)
	}
	if ok && len(data.rows) > 0 {
		if appshell.frame_push_clip(f, list) {
			first, end := appshell.list_range(&s.list, list, len(data.rows), ROW)
			for i in first ..< end {
				draw_row(s, v, f, list, data, i)
			}
			appshell.frame_pop_clip(f)
		}
		draw_panel(s, v, f, data)
	} else if ok {
		sub: [256]u8
		text := fmt.bprintf(
			sub[:],
			"No instances in profile %s. Create them with: noko instance create --store ~/.noko/nokoapp/instances …",
			instances.text_string(&data.profile),
		)
		appshell.frame_label(f, text, .Body, x, list.top + 27, width, theme.ink_secondary)
	} else if problem == "" {
		appshell.frame_label(f, "Loading instances…", .Body, x, list.top + 27, width, theme.ink_secondary)
	}
}

@(private)
screen_build :: proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {
	s := (^Screen_State)(state)
	s.prompt_drawn = 0
	if appshell.frame_push_above_bar(f, v.area) {
		draw_body(s, v, f)
		appshell.frame_pop_clip(f)
	}
	draw_bar(s, v, f)
}

// Selecting another instance withdraws the prompt.
@(private)
select_row :: proc(s: ^Screen_State, data: ^Data, index: int) -> bool {
	row := &data.rows[index]
	if s.has && row.scope == s.scope && row.identity == s.identity {
		s.index, s.indexed = index, data.stamp
		return false
	}
	s.has, s.scope, s.identity, s.index, s.indexed = true, row.scope, row.identity, index, data.stamp
	s.note_n = 0
	s.desktop.selected, s.desktop.access_at = 0, 0
	if armed(s) {step(s, {kind = .Back})}
	return true
}

@(private)
arm :: proc(s: ^Screen_State, data: ^Data, v: ^appshell.View, subject: u64, session: u64) -> bool {
	index, found := selected_index(s, data)
	if !found || !is_live(v, subject) {return false}
	changed, _ := step(s, {kind = .Arm, run = subject, live = true})
	if changed {
		row := &data.rows[index]
		s.name = row.name if row.name.n > 0 else row.identity
		s.session = session
		s.note_n = 0
	}
	return changed
}

@(private)
confirm_yes :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	// Only the prompt that is on screen now may be answered.
	if s.prompt_drawn != s.confirm.run || !appshell.view_presented(v) {return false}
	subject := s.confirm.run
	changed, send := step(s, {kind = .Confirm, live = is_live(v, subject)})
	if send {
		verb := VERB_REMOVE
		key := subject
		if subject & STOP_SUBJECT != 0 {verb, key = VERB_STOP, subject & ~STOP_SUBJECT}
		ticket, ok := appshell.view_post(v, verb, key)
		if ok {
			step(s, {kind = .Posted, ticket = ticket})
		} else {
			step(s, {kind = .Refused})
			s.note_n = len(fmt.bprint(s.note[:], "Too many requests are waiting. Try again."))
		}
	}
	return changed
}

@(private)
clicked :: proc(s: ^Screen_State, v: ^appshell.View, t: appshell.Target) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	if t.kind >= DESK_RUN && t.kind <= DESK_NEXT_ACCESS {return desktop_click(s, v, data, t)}
	switch t.kind {
	case KIND_ROW:
		index, opened := screenfence.key_open(t.key, data.stamp, len(data.rows))
		if !opened {return false}
		changed := select_row(s, data, index)
		need(s, v)
		return changed
	case KIND_REMOVE:
		index, found := selected_index(s, data)
		if !found || t.key != screenfence.key_make(data.stamp, index) {return false}
		return arm(s, data, v, t.key, 0)
	case KIND_STOP:
		if !detailed(s, data) || !newest_active(&data.detail) || data.stop == 0 || data.stop != t.key {return false}
		return arm(s, data, v, t.key | STOP_SUBJECT, data.detail.runs[0].session)
	case KIND_KEEP:
		changed, _ := step(s, {kind = .Back})
		return changed
	case KIND_YES:
		if t.key != s.confirm.run & appshell.MAX_TARGET_KEY {return false}
		return confirm_yes(s, v)
	}
	return false
}

@(private)
key_down :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	switch e.key {
	case window.KEY_UP, window.KEY_DOWN:
		data, ok := data_of(v)
		if !ok {return false}
		selected: Maybe(int)
		if i, found := selected_index(s, data); found {selected = i}
		// Arrow keys carry the Function and Numeric_Pad flags.
		modified := e.modifiers & {.Shift, .Control, .Option, .Command} != {}
		next, moved := appshell.list_step(selected, len(data.rows), e.key, modified)
		if !moved {return false}
		changed := select_row(s, data, next)
		revealed := appshell.list_reveal(&s.list, list_area(v), len(data.rows), ROW, next)
		need(s, v)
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
set_note :: proc(s: ^Screen_State, code: u8) {
	stopped := s.session != 0
	name := instances.text_string(&s.name)
	text: string
	switch code {
	case u8(Code.Done):
		if stopped {
			text = fmt.bprintf(s.note[:], "Stop requested. Run %d ends after its current work.", s.session)
		} else {
			text = fmt.bprintf(s.note[:], "Removed %s.", name)
		}
	case u8(Code.Settled):
		text = fmt.bprintf(s.note[:], "Run %d has already ended.", s.session)
	case u8(Code.Stale):
		text = fmt.bprintf(s.note[:], "%s changed. Look at it again and repeat.", name)
	case u8(Code.Running):
		text = fmt.bprintf(s.note[:], "%s has a run. Stop it first.", name)
	case u8(Code.Busy):
		text = fmt.bprint(s.note[:], "The instance store is in use. Try again.")
	case u8(Code.Unreachable):
		text = fmt.bprintf(s.note[:], "Run %d could not be reached. Try again.", s.session)
	case u8(Code.Uncertain):
		text = fmt.bprint(s.note[:], "The result is not known. Look at the list again.")
	case:
		text = fmt.bprint(s.note[:], "The change failed. Nothing is known to have changed.")
	}
	s.note_n = len(text)
}

@(private)
screen_event :: proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
	s := (^Screen_State)(state)
	switch e.kind {
	case .Click:
		return clicked(s, v, e.target)
	case .Scroll:
		data, ok := data_of(v)
		if !ok {return false}
		return appshell.list_scroll(&s.list, list_area(v), len(data.rows), ROW, e)
	case .Key:
		return key_down(s, v, e)
	case .Data:
		if data, ok := data_of(v); ok {reindex(s, data)}
		if armed(s) && !is_live(v, s.confirm.run) {step(s, {kind = .Data})}
		need(s, v)
		return true
	case .Outcome:
		if desktop_outcome(s, v, e.outcome) {return true}
		if s.ask.ticket != 0 && e.outcome.ticket == s.ask.ticket {
			// A stale request is asked again by the next need.
			s.ask, _ = screenfence.ask_step(s.ask, {kind = .Outcome, ticket = e.outcome.ticket, done = e.outcome.code == u8(Code.Done)})
		} else {
			changed, _ := step(s, {kind = .Outcome, ticket = e.outcome.ticket})
			if changed {set_note(s, e.outcome.code)}
		}
		need(s, v)
		return true
	case .Shown:
		// Changes nothing that is drawn, so it asks for no rebuild.
		if s.prompt_drawn != 0 {step(s, {kind = .Shown, run = s.prompt_drawn})}
		// Other screens' results free the shared queue and tell this one nothing
		// but a redraw: ask again here. A full hub is tried once per shown frame.
		if s.ask_refused {need(s, v)}
		return false
	case .Hidden:
		if s.desktop.stamp != (appmodel.Desktop_Stamp{}) &&
		   s.desktop.stamp != appshell.view_desktop_stamp(v) {
			s.desktop.ticket, s.desktop.key, s.desktop.selected, s.desktop.access_at = 0, {}, 0, 0
			s.desktop.stamp, s.note_n = {}, 0
		}
		changed, _ := step(s, {kind = .Back})
		return changed
	case .Open_Key:
		return false
	}
	return false
}
