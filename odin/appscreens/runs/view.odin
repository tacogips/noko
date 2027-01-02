#+build darwin
// The screen on the main thread. It reads the snapshot, draws what is visible
// and keeps the selection and the confirmation. No IO.
package runs_screen

import "core:fmt"
import "core:mem"

import appshell "../../appshell"
import decide "../../appshell/decide"
import runhome "../../runhome"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
HEADER :: f32(64)
@(private)
PROBLEM_HEIGHT :: f32(32)
@(private)
BAR :: appshell.BAR_HEIGHT
@(private)
ROW :: f32(44)
@(private)
BUTTON :: f32(140)

@(private)
KIND_ROW :: u8(1)
@(private)
KIND_CANCEL :: u8(2)
@(private)
KIND_KEEP :: u8(3)
@(private)
KIND_YES :: u8(4)

@(private)
Screen_State :: struct {
	list:         appshell.List,
	selected:     u64, // a run number, so that new rows do not move it; 0 none
	confirm:      decide.Confirm,
	prompt_drawn: u64, // the run whose prompt the last build drew
	note:         [160]u8,
	note_n:       int,
	note_run:     u64,
	note_status:  bool, // Requested or Settled feedback
	place:        Place, // of a run number in the rows
	visits:       int, // rows drawn or compared, counted in tests
}

// Where a run or an attempt was last found in one publication. Never an
// address: the arena of a snapshot is gone with the next one.
Place :: struct {
	revision, key: u64, // revision 0: nothing yet
	at:            int, // -1: not in that publication
}

// The row of the run in rows, -1 none. One publication is searched once for a
// number; in the next one the old row is tried first. p remembers the answer and
// visits counts compared rows in tests. rescan is the caller's mutation control:
// search from the first row every time.
row_place :: proc(p: ^Place, revision, number: u64, rows: []Row, visits: ^int, rescan := false) -> int {
	if number == 0 {return -1}
	old := p^
	p^ = {revision, number, -1}
	if !rescan {
		if old.revision == revision && old.key == number {
			p^ = old
			return old.at
		}
		if old.at >= 0 && old.at < len(rows) {
			when ODIN_TEST {visits^ += 1}
			if rows[old.at].number == number {
				p.at = old.at
				return old.at
			}
		}
	}
	for row, i in rows {
		when ODIN_TEST {visits^ += 1}
		if row.number == number {
			p.at = i
			break
		}
	}
	return p.at
}

@(private)
screen_create :: proc(a: mem.Allocator) -> (rawptr, bool) {
	s, err := new(Screen_State, a)
	return s, err == nil
}

@(private)
screen_destroy :: proc(state: rawptr, a: mem.Allocator) {
	free((^Screen_State)(state), a)
}

// The Runs data, borrowed until the next model update.
data_of :: proc(v: ^appshell.View) -> (^Data, bool) {
	return appshell.view_data(v, ID, Data)
}

// "" when the last read of the runs worked. Borrowed like the data.
problem_of :: proc(v: ^appshell.View) -> string {
	return appshell.view_problem_of(v, ID)
}

@(private)
row_at :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data, number: u64) -> (int, bool) {
	at := row_place(&s.place, appshell.view_revision(v, ID), number, data.rows, &s.visits, MUTANT == "prefix_scan")
	return at, at >= 0
}

// The latest data shows the run as not ended.
@(private)
is_live :: proc(s: ^Screen_State, v: ^appshell.View, number: u64) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	i, found := row_at(s, v, data, number)
	return found && live(data.rows[i].state)
}

@(private)
is_ended :: proc(s: ^Screen_State, v: ^appshell.View, number: u64) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	i, found := row_at(s, v, data, number)
	return found && ended(data.rows[i].state)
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

@(private)
list_area :: proc(v: ^appshell.View) -> ui.Rect {
	top := HEADER
	if appshell.view_problem(v) != "" {top += PROBLEM_HEIGHT}
	return {v.area.left, v.area.top + top, v.area.width, max(v.area.height - top - BAR, 0)}
}

@(private)
state_color :: proc(theme: ^appshell.Theme, s: runhome.State) -> ui.Color {
	switch s {
	case .Running: return theme.sky
	case .Waiting, .Nonterminal: return theme.amber
	case .Completed: return theme.emerald
	case .Failed: return theme.coral
	case .Cancelled: return theme.ink_muted
	case .Not_Recorded, .Unreadable: return theme.ink_secondary
	}
	return theme.ink_secondary
}

@(private)
draw_row :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect, row: ^Row, index: int) {
	when ODIN_TEST {s.visits += 1}
	r := appshell.list_row(&s.list, area, ROW, index)
	theme := v.theme
	color := theme.subtle if row.number == s.selected else ui.Color{}
	// A number too large for a target is still drawn; the arrow keys reach it.
	if row.number <= appshell.MAX_TARGET_KEY {
		appshell.frame_target(f, r, {KIND_ROW, row.number}, color)
	} else if row.number == s.selected {
		appshell.frame_rect(f, r, color)
	}
	baseline := r.top + 27
	digits: [24]u8
	appshell.frame_label(f, fmt.bprintf(digits[:], "%d", row.number), .Strong, r.left + 24, baseline, 72, theme.ink)
	name: [160]u8
	title := "-"
	if row.workflow_n > 0 {
		title = fmt.bprintf(name[:], "%s v%d", string(row.workflow[:row.workflow_n]), row.version)
	}
	appshell.frame_label(f, title, .Body, r.left + 112, baseline, r.width - 112 - 340, theme.ink)
	appshell.frame_label(f, runhome.state_title(row.state), .Body, r.left + r.width - 320, baseline, 120, state_color(theme, row.state))
	detail: [32]u8
	text := string(row.cause[:row.cause_n])
	if row.cause_n == 0 && row.steps > 0 {
		text = fmt.bprintf(detail[:], "%d steps", row.steps)
	}
	appshell.frame_label(f, text, .Small, r.left + r.width - 190, baseline, 174, theme.ink_secondary)
}

@(private)
draw_bar :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	bar := appshell.bar_area(v.area)
	appshell.frame_rect(f, bar, theme.surface)
	right := ui.Rect{bar.left + bar.width - 16 - BUTTON, bar.top + 12, BUTTON, 32}
	x := bar.left + 24
	baseline := bar.top + 33
	text: [420]u8
	if armed(s) {
		prompt := appshell.Prompt {
			question = fmt.bprintf(text[:], "Cancel run %d?", s.confirm.run),
			yes = "Yes, cancel",
			// Exactly where "Cancel run" was, so a second click keeps the run.
			keep = "Keep running",
			yes_to = {KIND_YES, s.confirm.run},
			keep_to = {KIND_KEEP, s.confirm.run},
		}
		if appshell.frame_confirm(f, theme, bar, prompt) {s.prompt_drawn = s.confirm.run}
		return
	}
	data, ok := data_of(v)
	index, found := 0, false
	if ok {index, found = row_at(s, v, data, s.selected)}
	has_note := s.note_n > 0 && s.note_run == s.selected
	line := ""
	if found && ended(data.rows[index].state) {
		row := &data.rows[index]
		title := runhome.state_title(row.state)
		if has_note && !s.note_status {
			line = fmt.bprintf(text[:], "Run %d: %s. %s", row.number, title, string(s.note[:s.note_n]))
		} else {
			line = fmt.bprintf(text[:], "Run %d: %s", row.number, title)
		}
	} else if has_note {
		line = string(s.note[:s.note_n])
	} else if s.confirm.phase == .Sent && s.confirm.run == s.selected {
		line = fmt.bprintf(text[:], "Cancelling run %d…", s.confirm.run)
	} else if found {
		row := &data.rows[index]
		if row.question_n > 0 {
			line = fmt.bprintf(text[:], "Run %d is waiting: %s", row.number, string(row.question[:row.question_n]))
		} else {
			line = fmt.bprintf(text[:], "Run %d: %s", row.number, runhome.state_title(row.state))
		}
	}
	appshell.frame_label(f, line, .Body, x, baseline, right.left - x - 16, theme.ink)
	if found && live(data.rows[index].state) && s.confirm.phase != .Sent && s.selected <= appshell.MAX_TARGET_KEY {
		_ = appshell.frame_button(f, right, {KIND_CANCEL, s.selected}, "Cancel run", 16, theme.pill, theme.ink_inverse)
	}
}

@(private)
draw_body :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	area := v.area
	x := area.left + 24
	width := area.width - 48
	appshell.frame_label(f, "Runs", .Title, x, area.top + 30, width, theme.ink)
	data, ok := data_of(v)
	problem := appshell.view_problem(v)
	if ok {
		sub: [96]u8
		// While the list is being read the active count covers the rows
		// retained so far, read or not yet read again. It is provisional and may
		// rise or fall; the plus sign and the text mark it.
		more := "+" if data.loading else ""
		reading := ", still reading" if data.loading else ""
		text := fmt.bprintf(sub[:], "%d%s active, %d in total%s", data.active, more, data.total, reading)
		if data.total > MAX_RUNS {
			text = fmt.bprintf(sub[:], "Showing the newest %d of %d%s", MAX_RUNS, data.total, reading)
		}
		appshell.frame_label(f, text, .Small, x, area.top + 50, width, theme.ink_secondary)
	}
	if problem != "" {
		appshell.frame_label(f, problem, .Body, x, area.top + HEADER + 21, width, theme.coral)
	}
	list := list_area(v)
	if ok && len(data.rows) > 0 {
		if appshell.frame_push_clip(f, list) {
			first, end := appshell.list_range(&s.list, list, len(data.rows), ROW)
			for i in first ..< end {
				draw_row(s, v, f, list, &data.rows[i], i)
			}
			appshell.frame_pop_clip(f)
		}
	} else if ok && !data.loading {
		appshell.frame_label(f, "No runs yet. Start one with: noko run <workflow>", .Body, x, list.top + 27, width, theme.ink_secondary)
	} else if ok || problem == "" {
		appshell.frame_label(f, "Loading runs…", .Body, x, list.top + 27, width, theme.ink_secondary)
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

@(private)
cancel_status :: proc(code: u8) -> bool {
	return code == u8(Cancel_Code.Requested) || code == u8(Cancel_Code.Settled)
}

@(private)
clear_note :: proc(s: ^Screen_State) {
	s.note_n, s.note_run, s.note_status = 0, 0, false
}

@(private)
set_note :: proc(s: ^Screen_State, code: u8, run: u64) {
	s.note_run, s.note_status = run, cancel_status(code)
	switch code {
	case u8(Cancel_Code.Requested):
		s.note_n = len(fmt.bprintf(s.note[:], "Cancel requested. Run %d stops after its current work.", run))
	case u8(Cancel_Code.Settled):
		s.note_n = len(fmt.bprintf(s.note[:], "Run %d has stopped.", run))
	case u8(Cancel_Code.Unavailable):
		s.note_n = len(fmt.bprintf(s.note[:], "Run %d could not be reached. Try again.", run))
	case:
		s.note_n = len(fmt.bprintf(s.note[:], "Run %d could not be cancelled. See: noko session show %d", run, run))
	}
}

// Selecting another run withdraws the prompt.
@(private)
select :: proc(s: ^Screen_State, number: u64) -> bool {
	if number == s.selected {return false}
	s.selected = number
	clear_note(s)
	if armed(s) && s.confirm.run != number {step(s, {kind = .Back})}
	return true
}

@(private)
confirm_yes :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	// Only the prompt that is on screen now may be answered.
	if s.prompt_drawn != s.confirm.run || !appshell.view_presented(v) {return false}
	run := s.confirm.run
	changed, send := step(s, {kind = .Confirm, live = is_live(s, v, run)})
	if send {
		ticket, ok := appshell.view_post(v, VERB_CANCEL, run)
		if ok {
			step(s, {kind = .Posted, ticket = ticket})
		} else {
			step(s, {kind = .Refused})
			s.note_run, s.note_status = run, false
			s.note_n = len(fmt.bprint(s.note[:], "Too many requests are waiting. Try again."))
		}
	}
	return changed
}

@(private)
reveal :: proc(s: ^Screen_State, v: ^appshell.View, number: u64) {
	data, ok := data_of(v)
	if !ok {return}
	if i, found := row_at(s, v, data, number); found {
		appshell.list_reveal(&s.list, list_area(v), len(data.rows), ROW, i)
	}
}

@(private)
clicked :: proc(s: ^Screen_State, v: ^appshell.View, t: appshell.Target) -> bool {
	switch t.kind {
	case KIND_ROW:
		return select(s, t.key)
	case KIND_CANCEL:
		if t.key != s.selected || !is_live(s, v, t.key) {return false}
		changed, _ := step(s, {kind = .Arm, run = t.key, live = true})
		if changed {clear_note(s)}
		return changed
	case KIND_KEEP:
		changed, _ := step(s, {kind = .Back})
		return changed
	case KIND_YES:
		if t.key != s.confirm.run {return false}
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
		if i, found := row_at(s, v, data, s.selected); found {selected = i}
		// Arrow keys carry the Function and Numeric_Pad flags.
		modified := e.modifiers & {.Shift, .Control, .Option, .Command} != {}
		next, moved := appshell.list_step(selected, len(data.rows), e.key, modified)
		if !moved {return false}
		changed := select(s, data.rows[next].number)
		// The destination is known: nothing is searched for it.
		s.place = {appshell.view_revision(v, ID), s.selected, next}
		revealed := appshell.list_reveal(&s.list, list_area(v), len(data.rows), ROW, next)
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
		if armed(s) && !is_live(s, v, s.confirm.run) {step(s, {kind = .Data})}
		if s.note_status && s.note_run == s.selected && is_ended(s, v, s.selected) {
			clear_note(s)
		}
		return true
	case .Outcome:
		run := s.confirm.run
		changed, _ := step(s, {kind = .Outcome, ticket = e.outcome.ticket})
		if changed && run == s.selected && !(cancel_status(e.outcome.code) && is_ended(s, v, run)) {
			set_note(s, e.outcome.code, run)
		}
		return true
	case .Shown:
		// Changes nothing that is drawn, so it asks for no rebuild.
		if s.prompt_drawn != 0 {step(s, {kind = .Shown, run = s.prompt_drawn})}
		return false
	case .Hidden:
		changed, _ := step(s, {kind = .Back})
		return changed
	case .Open_Key:
		select(s, e.open)
		reveal(s, v, e.open)
		return true
	}
	return false
}

@(private)
screen_menu :: proc(state: rawptr, v: ^appshell.View, m: ^appshell.Menu) {
	data, ok := data_of(v)
	if !ok {return}
	m.badge += data.active
	if data.loading {m.partial = true}
	text: [200]u8
	for &row in data.rows {
		if !live(row.state) {continue}
		name := "-"
		if row.workflow_n > 0 {name = string(row.workflow[:row.workflow_n])}
		if !appshell.menu_add(m, fmt.bprintf(text[:], "%d  %s  %s", row.number, name, runhome.state_title(row.state)), row.number) {
			break
		}
	}
}
