#+build darwin
// The screen on the main thread: counts and runs that need a person from the
// Runs data, then the service log. No IO.
package operations_screen

import "core:fmt"
import "core:mem"

import appmodel "../../appmodel"
import appshell "../../appshell"
import runhome "../../runhome"
import runs_screen "../runs"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private)
LEFT :: f32(24)
@(private)
TILES_TOP :: f32(64)
@(private)
TILE_HEIGHT :: f32(64)
@(private)
TILE_WIDTH :: f32(160)
@(private)
ATTENTION_TOP :: f32(152)
@(private)
ATTENTION_ROW :: f32(36)
@(private)
ATTENTION_ROWS :: 5
@(private)
SERVICES_TOP :: ATTENTION_TOP + 28 + ATTENTION_ROW * ATTENTION_ROWS + 16
@(private)
SERVICE_ROW :: f32(24)
@(private)
MAX_SHOWN_SERVICES :: 6
@(private)
LOG_ROW :: f32(24)

@(private)
Screen_State :: struct {
	attention, log: appshell.List,
	local: Local_Screen,
	counted:        Tally, // of the Runs publication below; counts and row indices only
	counted_of:     u64, // that publication, 0 none
	visits:         int, // rows counted, in tests
}

// What the screen counts in the Runs data.
Tally :: struct {
	active, waiting, failed, completed: int,
	attention:                          [runs_screen.MAX_RUNS]u16, // row indices, newest first
	count:                              int,
}

@(private)
tally :: proc(data: ^runs_screen.Data) -> (out: Tally) {
	for row, i in data.rows[:min(len(data.rows), runs_screen.MAX_RUNS)] {
		#partial switch row.state {
		case .Running, .Nonterminal: out.active += 1
		case .Waiting: out.waiting += 1
		case .Failed: out.failed += 1
		case .Completed: out.completed += 1
		}
		#partial switch row.state {
		case .Waiting, .Nonterminal, .Failed, .Unreadable:
			out.attention[out.count] = u16(i)
			out.count += 1
		}
	}
	return
}

// One pass over the rows for each publication of the Runs data, whichever of a
// build or an event comes first.
@(private)
tally_of :: proc(s: ^Screen_State, v: ^appshell.View, data: ^runs_screen.Data) -> ^Tally {
	revision := appshell.view_revision(v, runs_screen.ID)
	if revision != s.counted_of {
		s.counted = tally(data)
		s.counted_of = revision
		when ODIN_TEST {s.visits += min(len(data.rows), runs_screen.MAX_RUNS)}
	}
	return &s.counted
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

@(private)
log_of :: proc(v: ^appshell.View) -> (^Data, bool) {
	return appshell.view_data(v, ID, Data)
}

@(private)
attention_area :: proc(v: ^appshell.View) -> ui.Rect {
	return {v.area.left + LEFT, v.area.top + ATTENTION_TOP + 28, max(v.area.width - 2 * LEFT, 0), ATTENTION_ROW * ATTENTION_ROWS}
}

@(private)
shown_services :: proc(v: ^appshell.View) -> int {
	data, ok := log_of(v)
	return min(len(data.services), MAX_SHOWN_SERVICES) if ok else 0
}

@(private)
log_top :: proc(v: ^appshell.View) -> f32 {
	return SERVICES_TOP + 28 + SERVICE_ROW * f32(max(shown_services(v), 1)) + 16
}

@(private)
log_area :: proc(v: ^appshell.View) -> ui.Rect {
	top := log_top(v) + 44
	return {v.area.left + LEFT, v.area.top + top, max(v.area.width - 2 * LEFT, 0), max(v.area.height - top, 0)}
}

@(private)
state_color :: proc(theme: ^appshell.Theme, s: runhome.State) -> ui.Color {
	#partial switch s {
	case .Waiting, .Nonterminal: return theme.amber
	case .Failed: return theme.coral
	}
	return theme.ink_secondary
}

@(private)
event_color :: proc(theme: ^appshell.Theme, event: string) -> ui.Color {
	switch event {
	case "disabled", "aborted": return theme.coral
	case "restarted": return theme.amber
	}
	return theme.ink
}

@(private)
draw_tiles :: proc(v: ^appshell.View, f: ^appshell.Frame, t: ^Tally) {
	theme := v.theme
	tiles := [4]struct {
		name:  string,
		value: int,
		color: ui.Color,
	}{
		{"Active", t.active, theme.sky},
		{"Waiting", t.waiting, theme.amber},
		{"Failed", t.failed, theme.coral},
		{"Completed", t.completed, theme.emerald},
	}
	for tile, i in tiles {
		r := ui.Rect{v.area.left + LEFT + f32(i) * (TILE_WIDTH + 12), v.area.top + TILES_TOP, TILE_WIDTH, TILE_HEIGHT}
		appshell.frame_rect(f, r, theme.surface)
		digits: [24]u8
		appshell.frame_label(f, fmt.bprintf(digits[:], "%d", tile.value), .Title, r.left + 16, r.top + 30, r.width - 32, tile.color)
		appshell.frame_label(f, tile.name, .Small, r.left + 16, r.top + 50, r.width - 32, theme.ink_secondary)
	}
}

@(private)
draw_attention :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^runs_screen.Data, t: ^Tally) {
	theme := v.theme
	x := v.area.left + LEFT
	appshell.frame_label(f, "Needs attention", .Strong, x, v.area.top + ATTENTION_TOP + 16, 200, theme.ink)
	area := attention_area(v)
	if t.count == 0 {
		appshell.frame_label(f, "No run needs attention.", .Body, x, area.top + 23, area.width, theme.ink_secondary)
		return
	}
	if !appshell.frame_push_clip(f, area) {return}
	defer appshell.frame_pop_clip(f)
	first, end := appshell.list_range(&s.attention, area, t.count, ATTENTION_ROW)
	for i in first ..< end {
		row := &data.rows[t.attention[i]]
		r := appshell.list_row(&s.attention, area, ATTENTION_ROW, i)
		baseline := r.top + 23
		number: [24]u8
		appshell.frame_label(f, fmt.bprintf(number[:], "%d", row.number), .Strong, r.left, baseline, 64, theme.ink)
		name: [160]u8
		title := "-"
		if row.workflow_n > 0 {title = fmt.bprintf(name[:], "%s v%d", string(row.workflow[:row.workflow_n]), row.version)}
		appshell.frame_label(f, title, .Body, r.left + 72, baseline, 200, theme.ink)
		appshell.frame_label(f, runhome.state_title(row.state), .Body, r.left + 284, baseline, 100, state_color(theme, row.state))
		detail := string(row.question[:row.question_n]) if row.question_n > 0 else string(row.cause[:row.cause_n])
		appshell.frame_label(f, detail, .Body, r.left + 396, baseline, max(r.width - 396 - 240, 0), theme.ink_secondary)
		command: [64]u8
		appshell.frame_label(f, fmt.bprintf(command[:], "noko session show %d", row.number), .Small, r.left + r.width - 224, baseline, 224, theme.ink_secondary)
	}
}

@(private)
draw_services :: proc(v: ^appshell.View, f: ^appshell.Frame, data: ^Data) {
	theme := v.theme
	x := v.area.left + LEFT
	appshell.frame_label(f, "Service", .Strong, x, v.area.top + SERVICES_TOP + 16, 200, theme.ink)
	for i in 0 ..< min(len(data.services), MAX_SHOWN_SERVICES) {
		service := &data.services[i]
		baseline := v.area.top + SERVICES_TOP + 28 + f32(i) * SERVICE_ROW + 17
		event := text_of(&service.last.event)
		appshell.frame_label(f, text_of(&service.last.name), .Body, x, baseline, 160, theme.ink)
		appshell.frame_label(f, event, .Body, x + 172, baseline, 140, event_color(theme, event))
		appshell.frame_label(f, text_of(&service.last.detail), .Body, x + 324, baseline, 220, theme.ink_secondary)
		if service.restarts > 0 {
			count: [48]u8
			text := fmt.bprintf(count[:], "%d %s", service.restarts, "restart" if service.restarts == 1 else "restarts")
			appshell.frame_label(f, text, .Small, x + 556, baseline, 160, theme.amber)
		}
	}
}

@(private)
draw_log :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data) {
	theme := v.theme
	x := v.area.left + LEFT
	top := v.area.top + log_top(v)
	appshell.frame_label(f, "Service log", .Strong, x, top + 16, 200, theme.ink)
	note: [96]u8
	text := "The log has no times."
	if data.skipped > 0 {
		text = fmt.bprintf(
			note[:], "The log has no times. %d %s skipped.",
			data.skipped, "line was" if data.skipped == 1 else "lines were",
		)
	}
	appshell.frame_label(f, text, .Small, x, top + 34, v.area.width - 2 * LEFT, theme.ink_secondary)
	area := log_area(v)
	if data.absent {
		appshell.frame_label(f, "No service events yet.", .Body, x, area.top + 17, area.width, theme.ink_secondary)
		return
	}
	if !appshell.frame_push_clip(f, area) {return}
	defer appshell.frame_pop_clip(f)
	first, end := appshell.list_range(&s.log, area, len(data.entries), LOG_ROW)
	for i in first ..< end {
		entry := &data.entries[i]
		r := appshell.list_row(&s.log, area, LOG_ROW, i)
		baseline := r.top + 17
		event := text_of(&entry.event)
		appshell.frame_label(f, text_of(&entry.name), .Body, r.left, baseline, 160, theme.ink)
		appshell.frame_label(f, event, .Body, r.left + 172, baseline, 140, event_color(theme, event))
		appshell.frame_label(f, text_of(&entry.detail), .Body, r.left + 324, baseline, r.width - 324, theme.ink_secondary)
	}
}

@(private)
screen_build :: proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {
	s := (^Screen_State)(state)
	theme := v.theme
	x := v.area.left + LEFT
	width := v.area.width - 2 * LEFT
	appshell.frame_label(f, "Operations", .Title, x, v.area.top + 30, 200, theme.ink)
	local_toggle(&s.local, v, f)
	if s.local.active {draw_local(&s.local, v, f); return}
	problem := appshell.view_problem(v)
	if data, ok := log_of(v); problem == "" && ok {problem = appmodel.problem_text(&data.overview_problem)}
	if problem != "" {
		appshell.frame_label(f, problem, .Body, x + 220, v.area.top + 30, max(width - 220, 0), theme.coral)
	}
	runs, ok := runs_screen.data_of(v)
	// The counts come from another source: its failures are told apart from ours.
	if failed := runs_screen.problem_of(v); failed != "" {
		stale: [200]u8
		text := fmt.bprintf(stale[:], "%s %s", "Counts may be out of date." if ok else "Runs not counted.", failed)
		appshell.frame_label(f, text, .Small, x, v.area.top + 50, width, theme.coral)
	} else if ok && !runs.loading {
		if runs.total > runs_screen.MAX_RUNS {
			sub: [96]u8
			text := fmt.bprintf(sub[:], "In the newest %d of %d runs", runs_screen.MAX_RUNS, runs.total)
			appshell.frame_label(f, text, .Small, x, v.area.top + 50, width, theme.ink_secondary)
		}
	} else {
		appshell.frame_label(f, "Counting runs…", .Small, x, v.area.top + 50, width, theme.ink_secondary)
	}
	if ok {
		t := tally_of(s, v, runs)
		draw_tiles(v, f, t)
		draw_attention(s, v, f, runs, t)
	}
	if data, has := log_of(v); has {
		draw_services(v, f, data)
		draw_log(s, v, f, data)
	}
}

@(private)
screen_event :: proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
	s := (^Screen_State)(state)
	if local_event(&s.local, v, e) {return true}
	if s.local.active {return false}
	#partial switch e.kind {
	case .Scroll:
		if runs, ok := runs_screen.data_of(v); ok && ui.rect_contains(attention_area(v), e.point) {
			t := tally_of(s, v, runs)
			return appshell.list_scroll(&s.attention, attention_area(v), t.count, ATTENTION_ROW, e)
		}
		data, ok := log_of(v)
		if !ok {return false}
		return appshell.list_scroll(&s.log, log_area(v), len(data.entries), LOG_ROW, e)
	case .Data:
		return true
	}
	return false
}
