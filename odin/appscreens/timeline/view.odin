#+build darwin
// The screen on the main thread. It reads the snapshots, draws what is visible,
// keeps the selection and asks the worker to follow it. No IO.
package timeline_screen

import "core:fmt"
import "core:mem"

import appmodel "../../appmodel"
import appshell "../../appshell"
import runhome "../../runhome"
import runhost "../../runhost"
import runs_screen "../runs"
import rundecide "decide"
import markdown "markdown"
import runtrace "trace"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
RUNS_WIDTH :: f32(240)
@(private)
HEADER :: f32(64)
@(private)
RUN_ROW :: f32(44)
@(private)
TABS_HEIGHT :: f32(36)
@(private)
BODY :: f32(100)
@(private)
STEP_ROW :: f32(28)
@(private)
EVENT_ROW :: f32(24)
@(private)
PANE :: f32(240)
@(private)
PANE_HEAD :: f32(28)
@(private)
LINE :: f32(18)
@(private)
TRACK_LEFT :: f32(448)
@(private)
BAR_HEIGHT :: f32(10)

@(private)
KIND_RUN :: u8(1)
@(private)
KIND_STEP :: u8(2)
@(private)
KIND_STEPS_TAB :: u8(3)
@(private)
KIND_EVENTS_TAB :: u8(4)

@(private)
Tab :: enum u8 {
	Steps,
	Events,
}

@(private)
Focus :: enum u8 {
	Runs,
	Rows,
}

@(private)
Screen_State :: struct {
	runs, steps, events, output: appshell.List,
	run_place:                   runs_screen.Place, // of a run number in the Runs rows
	attempt_place:               runs_screen.Place, // of an attempt in the steps
	visits:                      int, // rows drawn or compared, counted in tests
	run, attempt:                u64, // 0: none
	instance:                    appmodel.Instance_Run,
	stamp:                       appmodel.Desktop_Stamp,
	generation, posted_generation: u64,
	instance_open_ticket:        u64,
	tab:                         Tab,
	focus:                       Focus,
	follow:                      rundecide.Follow,
	output_selected:             bool, // a selection that requires a follow request
	output_request, output_ticket: u64, // most recent follow dispatch
	blocked_revision:            u64, // output suppressed after a failed read
	pane_key:                    Output_Key,
}

@(private)
screen_create :: proc(a: mem.Allocator) -> (rawptr, bool) {
	s, err := new(Screen_State, a)
	if err != nil {return nil, false}
	s.follow = rundecide.follow_start()
	return s, true
}

@(private)
screen_destroy :: proc(state: rawptr, a: mem.Allocator) {
	free((^Screen_State)(state), a)
}

@(private)
timeline_of :: proc(v: ^appshell.View) -> (^Data, bool) {
	return appshell.view_data(v, ID, Data)
}

@(private)
visit :: proc(s: ^Screen_State) {
	when ODIN_TEST {s.visits += 1}
}

@(private)
is_attempt :: proc(s: ^Screen_State, data: ^Data, index: int, attempt: u64) -> bool {
	visit(s)
	return data.attempts[index].attempt == attempt
}

// The row of the run in the Runs data, -1 none.
@(private)
run_at :: proc(s: ^Screen_State, v: ^appshell.View, data: ^runs_screen.Data, number: u64) -> int {
	revision := appshell.view_revision(v, runs_screen.ID)
	return runs_screen.row_place(&s.run_place, revision, number, data.rows, &s.visits, MUTANT == "prefix_scan")
}

// The same for an attempt of the Timeline data.
@(private)
attempt_at :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data, attempt: u64) -> int {
	if attempt == 0 {return -1}
	revision := appshell.view_revision(v, ID)
	old := s.attempt_place
	s.attempt_place = {revision, attempt, -1}
	use_cached := MUTANT != "prefix_scan"
	if use_cached {
		if old.revision == revision && old.key == attempt {
			s.attempt_place = old
			return old.at
		}
		if old.at >= 0 && old.at < len(data.attempts) && is_attempt(s, data, old.at, attempt) {
			s.attempt_place.at = old.at
			return old.at
		}
	}
	for i in 0 ..< len(data.attempts) {
		if is_attempt(s, data, i, attempt) {
			s.attempt_place.at = i
			break
		}
	}
	return s.attempt_place.at
}

// ---- layout ------------------------------------------------------------------

@(private)
runs_area :: proc(v: ^appshell.View) -> ui.Rect {
	return {v.area.left, v.area.top + HEADER, RUNS_WIDTH, max(v.area.height - HEADER, 0)}
}

@(private)
steps_area :: proc(v: ^appshell.View) -> ui.Rect {
	return {v.area.left + RUNS_WIDTH, v.area.top + BODY, max(v.area.width - RUNS_WIDTH, 0), max(v.area.height - BODY - PANE, 0)}
}

@(private)
events_area :: proc(v: ^appshell.View) -> ui.Rect {
	return {v.area.left + RUNS_WIDTH, v.area.top + BODY, max(v.area.width - RUNS_WIDTH, 0), max(v.area.height - BODY, 0)}
}

@(private)
pane_area :: proc(v: ^appshell.View) -> ui.Rect {
	return {v.area.left + RUNS_WIDTH, v.area.top + max(v.area.height - PANE, 0), max(v.area.width - RUNS_WIDTH, 0), PANE}
}

@(private)
lines_area :: proc(v: ^appshell.View) -> ui.Rect {
	pane := pane_area(v)
	return {pane.left, pane.top + PANE_HEAD, pane.width, max(pane.height - PANE_HEAD, 0)}
}

// ---- words -------------------------------------------------------------------

// Rounded down.
@(private)
duration_text :: proc(buf: []u8, ms: u64) -> string {
	switch {
	case ms < 1000:
		return fmt.bprintf(buf, "%d ms", ms)
	case ms < 60_000:
		return fmt.bprintf(buf, "%d.%d s", ms / 1000, ms % 1000 / 100)
	case ms < 3_600_000:
		return fmt.bprintf(buf, "%d m %02d s", ms / 60_000, ms % 60_000 / 1000)
	}
	return fmt.bprintf(buf, "%d h %02d m", ms / 3_600_000, ms % 3_600_000 / 60_000)
}

@(private)
phase_title :: proc "contextless" (p: runtrace.Phase) -> string {
	switch p {
	case .Reserved: return "Reserved"
	case .Running: return "Running"
	case .Waiting: return "Waiting"
	case .Answered: return "Answered"
	case .Rejected: return "Rejected"
	case .Done: return "Done"
	case .Failed: return "Failed"
	case .Unlaunched: return "Unlaunched"
	case .Uncertain: return "Uncertain"
	case .Replaced: return "Replaced"
	}
	return ""
}

@(private)
phase_color :: proc(theme: ^appshell.Theme, p: runtrace.Phase) -> ui.Color {
	switch p {
	case .Running: return theme.sky
	case .Reserved, .Waiting, .Answered, .Rejected: return theme.amber
	case .Done: return theme.emerald
	case .Failed, .Uncertain: return theme.coral
	case .Unlaunched, .Replaced: return theme.ink_muted
	}
	return theme.ink_muted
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

// The name of a step, or its number when the names are unknown.
@(private)
step_name :: proc(buf: []u8, data: ^Data, step: u32) -> string {
	if int(step) < len(data.steps) {return data.steps[step]}
	return fmt.bprintf(buf, "step %d", step + 1)
}

// The end of the shown time: the last event when no process owns an open run.
@(private)
Shown_Time :: struct {
	now:         u64,
	not_running: bool,
}

@(private)
shown_time :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) -> Shown_Time {
	runs, ok := runs_screen.data_of(v)
	if ok && data.instance.session == 0 {
		if i := run_at(s, v, runs, data.run); i >= 0 {
			state := runs.rows[i].state
			if runs_screen.live(state) && state != .Running {
				last := data.events[len(data.events) - 1].at if len(data.events) > 0 else 0
				return {now = last, not_running = true}
			}
		}
	}
	return {now = data.now}
}

// ---- drawing -----------------------------------------------------------------

@(private)
draw_run_row :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect, row: ^runs_screen.Row, index: int) {
	visit(s)
	r := appshell.list_row(&s.runs, area, RUN_ROW, index)
	theme := v.theme
	color := theme.subtle if row.number == s.run && s.instance.session == 0 else ui.Color{}
	// A number above the key limit is still drawn; the arrow keys reach it.
	if row.number <= MAX_RUN {
		appshell.frame_target(f, r, {KIND_RUN, row.number}, color)
	} else if row.number == s.run && s.instance.session == 0 {
		appshell.frame_rect(f, r, color)
	}
	baseline := r.top + 27
	digits: [24]u8
	appshell.frame_label(f, fmt.bprintf(digits[:], "%d", row.number), .Strong, r.left + 16, baseline, 44, theme.ink)
	name: [160]u8
	title := "-"
	if row.workflow_n > 0 {title = string(row.workflow[:row.workflow_n])}
	appshell.frame_label(f, fmt.bprintf(name[:], "%s", title), .Body, r.left + 64, baseline, 92, theme.ink)
	appshell.frame_label(f, runhome.state_title(row.state), .Small, r.left + 160, baseline, 72, state_color(theme, row.state))
}

// The detail of the selected run stays when the rows go: the space right of the
// run column is its own then.
@(private)
detail_remains :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	if s.run == 0 || (s.instance.session == 0 && s.run > MAX_RUN) {return false}
	data, ok := timeline_of(v)
	return ok && selection_current(s, v, data) && data.recorded
}

@(private)
draw_runs :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	data, ok := runs_screen.data_of(v)
	list := runs_area(v)
	appshell.frame_rect(f, {list.left + list.width - 1, list.top, 1, list.height}, v.theme.hairline)
	// A failed read of the runs keeps the last rows: say that they may be old.
	problem := runs_screen.problem_of(v)
	if !ok || len(data.rows) == 0 {
		text := "Loading runs…"
		color := v.theme.ink_secondary
		if problem != "" {
			text, color = problem, v.theme.coral
		} else if ok && !data.loading {
			text = "No runs yet. Start one with: noko run <workflow>"
		}
		x, width := v.area.left + 256, v.area.width - 272
		if detail_remains(s, v) {x, width = v.area.left + 24, RUNS_WIDTH - 32}
		appshell.frame_label(f, text, .Body, x, list.top + 27, width, color)
		return
	}
	if problem != "" {
		stale: [200]u8
		text := fmt.bprintf(stale[:], "Out of date. %s", problem)
		appshell.frame_label(f, text, .Small, v.area.left + 24, v.area.top + 50, RUNS_WIDTH - 32, v.theme.coral)
	}
	if appshell.frame_push_clip(f, list) {
		first, end := appshell.list_range(&s.runs, list, len(data.rows), RUN_ROW)
		for i in first ..< end {
			draw_run_row(s, v, f, list, &data.rows[i], i)
		}
		appshell.frame_pop_clip(f)
	}
}

@(private)
draw_head :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, time: Shown_Time) {
	theme := v.theme
	x := v.area.left + 256
	width := v.area.width - 272
	title: [256]u8
	workflow: [160]u8
	text := fmt.bprintf(title[:], "Run %d", data.run)
	if data.instance.session != 0 {
		b := &data.instance.binding
		scope := "user" if b.scope == .User else "project"
		state := "In progress"
		#partial switch data.ending {
		case .Succeeded: state = "Completed"
		case .Cancelled: state = "Cancelled"
		case .None:
		case: state = "Failed"
		}
		text = fmt.bprintf(title[:], "%s / %s / %s · session %d · %s",
			appmodel.desktop_string(&b.profile), scope, appmodel.desktop_string(&b.identity), data.run, state)
	}
	if runs, ok := runs_screen.data_of(v); ok && data.instance.session == 0 {
		if i := run_at(s, v, runs, data.run); i >= 0 {
			row := &runs.rows[i]
			name := ""
			if row.workflow_n > 0 {
				name = fmt.bprintf(workflow[:], " · %s v%d", string(row.workflow[:row.workflow_n]), row.version)
			}
			text = fmt.bprintf(
				title[:], "Run %d%s · %s%s",
				data.run, name, runhome.state_title(row.state), " · not running" if time.not_running else "",
			)
		}
	}
	appshell.frame_label(f, text, .Strong, x, v.area.top + 30, width, theme.ink)
	steps := data.step_count
	span: [32]u8
	sub: [64]u8
	second := fmt.bprintf(sub[:], "%d %s · %s", steps, "step" if steps == 1 else "steps", duration_text(span[:], time.now))
	appshell.frame_label(f, second, .Small, x, v.area.top + 50, width, theme.ink_secondary)
}

@(private)
draw_tabs :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	top := v.area.top + HEADER
	steps := ui.Rect{v.area.left + 256, top, 96, TABS_HEIGHT}
	events := ui.Rect{steps.left + 96, top, 96, TABS_HEIGHT}
	appshell.frame_target(f, steps, {KIND_STEPS_TAB, 0}, theme.subtle if s.tab == .Steps else ui.Color{})
	appshell.frame_target(f, events, {KIND_EVENTS_TAB, 0}, theme.subtle if s.tab == .Events else ui.Color{})
	appshell.frame_label(f, "Steps", .Strong, steps.left + 24, top + 23, 64, theme.ink)
	appshell.frame_label(f, "Events", .Strong, events.left + 24, top + 23, 64, theme.ink)
}

@(private)
draw_step_row :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect, data: ^Data, time: Shown_Time, index: int) {
	visit(s)
	row := &data.attempts[index]
	r := appshell.list_row(&s.steps, area, STEP_ROW, index)
	theme := v.theme
	selected := row.attempt == s.attempt
	// The shell drops captured targets when a typed Open changes selection.
	// Numeric targets retain the run number packed into their key.
	if key, ok := step_key(data, row.attempt); ok {
		appshell.frame_target(f, r, {KIND_STEP, key}, theme.surface if selected else ui.Color{})
	}
	baseline := r.top + 19
	plain: [32]u8
	name := step_name(plain[:], data, row.ticket.step)
	numbered: [160]u8
	if row.ordinal > 1 {name = fmt.bprintf(numbered[:], "%s #%d", name, row.ordinal)}
	appshell.frame_label(f, name, .Body, r.left + 16, baseline, 220, theme.ink)
	appshell.frame_label(f, phase_title(row.phase), .Body, r.left + 244, baseline, 100, phase_color(theme, row.phase))
	track := ui.Rect{r.left + TRACK_LEFT, r.top + (STEP_ROW - BAR_HEIGHT) / 2, max(r.width - TRACK_LEFT - 16, 0), BAR_HEIGHT}
	appshell.frame_rect(f, track, theme.subtle)
	if !row.launched {return}
	end := row.ended if row.closed else time.now
	end = max(end, row.started)
	span: [32]u8
	appshell.frame_label(f, duration_text(span[:], end - row.started), .Small, r.left + 352, baseline, 80, theme.ink_secondary)
	left, right := rundecide.bar(row.started, end, max(time.now, 1), i64(f64(track.width) * 64))
	if right > left {
		bar := ui.Rect{track.left + f32(left) / 64, track.top, f32(right - left) / 64, track.height}
		appshell.frame_rect(f, bar, phase_color(theme, row.phase))
	}
}

// What the pane says instead of output; "" when the lines are shown.
@(private)
pane_message :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) -> string {
	NONE :: "Select a step to see its output."
	if attempt_at(s, v, data, s.attempt) < 0 {return NONE}
	if !output_current(s, v, data) {return "Loading output…"}
	switch data.output {
	case .None: return NONE
	case .Pending: return "This step has not finished."
	case .Not_Stored: return "The output of this step is not stored."
	case .Damaged: return "The stored output does not match the run and is not shown."
	case .Unreadable: return "The output cannot be read."
	case .Withheld: return "The output could not be safely redacted and is not shown."
	case .Shown: return ""
	}
	return NONE
}

@(private)
output_current :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) -> bool {
	if !selection_current(s, v, data) || data.attempt != s.attempt || appshell.view_problem(v) != "" ||
	   (s.blocked_revision != 0 && s.blocked_revision == appshell.view_revision(v, ID)) {
		return false
	}
	// The matching key and receipt are required independently of the action ticket.
	// The ticket keeps an earlier publication of the same key behind a newer request.
	return !s.output_selected ||
	       (s.output_ticket != 0 && s.output_request == current_key(s) && data.output_ticket == s.output_ticket)
}

@(private)
draw_output_line :: proc(f: ^appshell.Frame, theme: ^appshell.Theme, r: ui.Rect, text: string, style: markdown.Style) {
	x, baseline := r.left + 16, r.top + 13
	font := appshell.Style.Small
	switch style.block {
	case .Plain:
	case .Heading:
		font, baseline = .Strong, r.top + 14
	case .List:
		x += f32(style.indent) * 4
		marker_width := f32(14)
		// Reserve the same gutter on ordered continuations as on the first row.
		if style.marker_columns > 0 {marker_width = 8 + f32(style.marker_columns) * 7}
		if style.bullet {
			appshell.frame_label(f, "•", .Small, x, baseline, min(marker_width, r.left + r.width - 16 - x), theme.ink)
		} else if style.marker_n > 0 {
			marker := style.marker
			appshell.frame_label(f, string(marker[:style.marker_n]), .Small, x, baseline, min(marker_width, r.left + r.width - 16 - x), theme.ink)
		}
		x += marker_width
	case .Quote:
		appshell.frame_rect(f, {x, r.top + 1, min(2, r.width - 32), LINE - 2}, theme.ink_muted)
		x += 10
	case .Code:
		appshell.frame_rect(f, {x, r.top, r.width - 32, LINE}, theme.subtle)
		x += 6
	}
	appshell.frame_label(f, text, font, x, baseline, r.left + r.width - 16 - x, theme.ink)
}

@(private)
draw_pane :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data) {
	theme := v.theme
	pane := pane_area(v)
	appshell.frame_rect(f, {pane.left, pane.top, pane.width, 1}, theme.hairline)
	head := "Output"
	plain: [32]u8
	titled: [160]u8
	if i := attempt_at(s, v, data, s.attempt); i >= 0 {
		head = fmt.bprintf(titled[:], "Output of %s", step_name(plain[:], data, data.attempts[i].ticket.step))
	}
	appshell.frame_label(f, head, .Strong, pane.left + 16, pane.top + 19, pane.width - 32, theme.ink)
	message := pane_message(s, v, data)
	if message != "" {
		appshell.frame_label(f, message, .Body, pane.left + 16, pane.top + 46, pane.width - 32, theme.ink_secondary)
		return
	}
	if data.output_key != s.pane_key {
		s.pane_key = data.output_key
		s.output = {}
	}
	area := lines_area(v)
	if !appshell.frame_push_clip(f, area) {return}
	defer appshell.frame_pop_clip(f)
	first, end := appshell.list_range(&s.output, area, len(data.lines), LINE)
	for i in first ..< end {
		visit(s)
		r := appshell.list_row(&s.output, area, LINE, i)
		style: markdown.Style
		if i < len(data.styles) {style = data.styles[i]}
		draw_output_line(f, theme, r, data.lines[i], style)
	}
}

@(private)
draw_steps :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, time: Shown_Time) {
	area := steps_area(v)
	if appshell.frame_push_clip(f, area) {
		first, end := appshell.list_range(&s.steps, area, len(data.attempts), STEP_ROW)
		for i in first ..< end {
			draw_step_row(s, v, f, area, data, time, i)
		}
		appshell.frame_pop_clip(f)
	}
	draw_pane(s, v, f, data)
}

@(private)
draw_events :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data) {
	area := events_area(v)
	if !appshell.frame_push_clip(f, area) {return}
	defer appshell.frame_pop_clip(f)
	theme := v.theme
	first, end := appshell.list_range(&s.events, area, len(data.events), EVENT_ROW)
	for i in first ..< end {
		visit(s)
		line := &data.events[i]
		r := appshell.list_row(&s.events, area, EVENT_ROW, i)
		baseline := r.top + 17
		names := runhost.event_row_names(line.row)
		span: [32]u8
		appshell.frame_label(f, duration_text(span[:], line.at), .Small, r.left + 16, baseline, 90, theme.ink_secondary)
		appshell.frame_label(f, names.kind, .Body, r.left + 112, baseline, 130, theme.ink)
		if line.row.has_key {
			plain: [32]u8
			appshell.frame_label(f, step_name(plain[:], data, line.step), .Body, r.left + 248, baseline, 200, theme.ink)
			number: [24]u8
			appshell.frame_label(f, fmt.bprintf(number[:], "%d", line.row.attempt), .Small, r.left + 456, baseline, 60, theme.ink_secondary)
		}
		appshell.frame_label(f, names.outcome, .Body, r.left + 524, baseline, 120, theme.ink)
		appshell.frame_label(f, names.cause, .Body, r.left + 652, baseline, r.width - 668, theme.ink_secondary)
	}
}

@(private)
screen_build :: proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {
	s := (^Screen_State)(state)
	theme := v.theme
	appshell.frame_label(f, "Timeline", .Title, v.area.left + 24, v.area.top + 30, RUNS_WIDTH - 24, theme.ink)
	// Names the refused run, also while the data of another one stays.
	if problem := appshell.view_problem(v); problem != "" {
		appshell.frame_label(f, problem, .Small, v.area.left + 256, v.area.top + 14, v.area.width - 272, theme.coral)
	}
	draw_runs(s, v, f)
	if s.run == 0 {return}
	// Such a number fits no request and no target: nothing is asked for it.
	if s.instance.session == 0 && s.run > MAX_RUN {
		big: [96]u8
		text := fmt.bprintf(big[:], "Run %d has a number too large to show its steps.", s.run)
		appshell.frame_label(f, text, .Body, v.area.left + 256, v.area.top + 30, v.area.width - 272, theme.ink_secondary)
		return
	}
	data, ok := timeline_of(v)
	note: [96]u8
	if s.instance.session != 0 && !view_instance_current(s, v) {
		appshell.frame_label(f, "Open a session again from the active profile.", .Body,
			v.area.left + 256, v.area.top + 30, v.area.width - 272, theme.ink_secondary)
		return
	}
	if !ok || !selection_current(s, v, data) {
		if s.instance.session != 0 && appshell.view_problem(v) != "" {return}
		kind := "instance session" if s.instance.session != 0 else "run"
		text := fmt.bprintf(note[:], "Loading %s %d…", kind, s.run)
		appshell.frame_label(f, text, .Body, v.area.left + 256, v.area.top + 30, v.area.width - 272, theme.ink_secondary)
		return
	}
	if !data.recorded {
		text := "This instance session is waiting for its journal." if s.instance.session != 0 else "This run has not written its first event yet."
		appshell.frame_label(f, text, .Body, v.area.left + 256, v.area.top + 30, v.area.width - 272, theme.ink_secondary)
		return
	}
	time := shown_time(s, v, data)
	draw_head(s, v, f, data, time)
	draw_tabs(s, v, f)
	if data.omitted > 0 {
		text := fmt.bprintf(note[:], "%d replaced attempts are not shown.", data.omitted)
		appshell.frame_label(f, text, .Small, v.area.left + 464, v.area.top + HEADER + 23, v.area.width - 480, theme.ink_secondary)
	}
	switch s.tab {
	case .Steps: draw_steps(s, v, f, data, time)
	case .Events: draw_events(s, v, f, data)
	}
}

// ---- input -------------------------------------------------------------------

@(private)
current_key :: proc(s: ^Screen_State) -> u64 {
	if s.instance.session != 0 {return s.attempt + 1}
	key, ok := show_key(s.run, s.attempt)
	return key if ok else 0
}

@(private)
pump :: proc(s: ^Screen_State, v: ^appshell.View) {
	key, due := rundecide.follow_due(&s.follow)
	if !due {return}
	ticket: u64
	ok: bool
	if key != 0 && s.instance.session != 0 {
		if !view_instance_current(s, v) {return}
		ticket, ok = post_instance(v.shell.model.hub, v.section, s.stamp, s.instance, s.attempt, s.generation)
		if !ok {v.shell.refused += {v.section}}
		if ok && s.instance_open_ticket == 0 {s.instance_open_ticket = ticket}
	} else {
		ticket, ok = appshell.view_post(v, VERB_SHOW, key)
	}
	if ok {
		rundecide.follow_posted(&s.follow, ticket)
		s.posted_generation = s.generation
		s.output_request, s.output_ticket = key, ticket
	}
}

@(private)
follow_selection :: proc(s: ^Screen_State, v: ^appshell.View) {
	rundecide.follow_want(&s.follow, current_key(s))
	pump(s, v)
}

// Another run clears the step, the row lists and the output offset.
@(private)
select_run :: proc(s: ^Screen_State, number: u64) -> bool {
	if number == s.run && s.instance.session == 0 {return false}
	if s.instance.session != 0 {reset_follow(s)}
	s.instance, s.stamp = {}, {}
	select_number(s, number)
	return true
}

@(private)
select_attempt :: proc(s: ^Screen_State, attempt: u64) -> bool {
	if attempt == s.attempt {return false}
	s.attempt = attempt
	s.output_selected = true
	s.output = {}
	return true
}

@(private)
clicked :: proc(s: ^Screen_State, v: ^appshell.View, t: appshell.Target) -> bool {
	changed := false
	switch t.kind {
	case KIND_RUN:
		changed = select_run(s, t.key) || s.focus != .Runs
		s.focus = .Runs
	case KIND_STEP:
		// Only a step of the run that is both chosen and held, and only while the
		// steps are shown: a step row stays in the scene until the next build.
		if s.tab != .Steps {return false}
		run, attempt := show_parts(t.key)
		if s.instance.session != 0 {
			if t.key == 0 || t.key > ATTEMPT_MASK {return false}
			run, attempt = s.run, t.key
		}
		data, ok := timeline_of(v)
		if !ok || run != s.run || !selection_current(s, v, data) || attempt_at(s, v, data, attempt) < 0 {return false}
		changed = select_attempt(s, attempt) || s.focus != .Rows
		s.focus = .Rows
	case KIND_STEPS_TAB, KIND_EVENTS_TAB:
		tab := Tab.Steps if t.kind == KIND_STEPS_TAB else Tab.Events
		changed = tab != s.tab || s.focus != .Rows
		s.tab, s.focus = tab, .Rows
	case:
		return false
	}
	follow_selection(s, v)
	return changed
}

@(private)
move_run :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event, modified: bool) -> bool {
	data, ok := runs_screen.data_of(v)
	if !ok {return false}
	selected: Maybe(int)
	if i := run_at(s, v, data, s.run); i >= 0 && s.instance.session == 0 {selected = i}
	next, moved := appshell.list_step(selected, len(data.rows), e.key, modified)
	if !moved {return false}
	changed := select_run(s, data.rows[next].number)
	s.run_place = {appshell.view_revision(v, runs_screen.ID), s.run, next}
	revealed := appshell.list_reveal(&s.runs, runs_area(v), len(data.rows), RUN_ROW, next)
	follow_selection(s, v)
	return changed || revealed
}

@(private)
move_row :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event, modified: bool) -> bool {
	data, ok := timeline_of(v)
	if !ok || !selection_current(s, v, data) {return false}
	if s.tab == .Events {
		// Events have no selection: the keys scroll by one row.
		if modified {return false}
		before := s.events.offset
		step := i64(EVENT_ROW) * 64
		s.events.offset += step if e.key == window.KEY_DOWN else -step
		appshell.list_range(&s.events, events_area(v), len(data.events), EVENT_ROW)
		return s.events.offset != before
	}
	selected: Maybe(int)
	if i := attempt_at(s, v, data, s.attempt); i >= 0 {selected = i}
	next, moved := appshell.list_step(selected, len(data.attempts), e.key, modified)
	if !moved {return false}
	changed := select_attempt(s, data.attempts[next].attempt)
	s.attempt_place = {appshell.view_revision(v, ID), s.attempt, next}
	revealed := appshell.list_reveal(&s.steps, steps_area(v), len(data.attempts), STEP_ROW, next)
	follow_selection(s, v)
	return changed || revealed
}

@(private)
key_down :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	// Arrow keys carry the Function and Numeric_Pad flags.
	modified := e.modifiers & {.Shift, .Control, .Option, .Command} != {}
	switch e.key {
	case window.KEY_LEFT, window.KEY_RIGHT:
		if modified {return false}
		focus := Focus.Runs if e.key == window.KEY_LEFT else Focus.Rows
		changed := focus != s.focus
		s.focus = focus
		return changed
	case window.KEY_UP, window.KEY_DOWN:
		if s.focus == .Runs {return move_run(s, v, e, modified)}
		return move_row(s, v, e, modified)
	}
	return false
}

@(private)
scrolled :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	if runs, ok := runs_screen.data_of(v); ok && ui.rect_contains(runs_area(v), e.point) {
		return appshell.list_scroll(&s.runs, runs_area(v), len(runs.rows), RUN_ROW, e)
	}
	data, ok := timeline_of(v)
	if !ok || !selection_current(s, v, data) {return false}
	if s.tab == .Events {
		return appshell.list_scroll(&s.events, events_area(v), len(data.events), EVENT_ROW, e)
	}
	if ui.rect_contains(steps_area(v), e.point) {
		return appshell.list_scroll(&s.steps, steps_area(v), len(data.attempts), STEP_ROW, e)
	}
	if !output_current(s, v, data) {return false}
	return appshell.list_scroll(&s.output, lines_area(v), len(data.lines), LINE, e)
}

@(private)
screen_event :: proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
	s := (^Screen_State)(state)
	switch e.kind {
	case .Click:
		return clicked(s, v, e.target)
	case .Scroll:
		return scrolled(s, v, e)
	case .Key:
		return key_down(s, v, e)
	case .Data:
		// A change of health alone also sends Data.
		if appshell.view_problem(v) != "" {s.blocked_revision = appshell.view_revision(v, ID)}
		_, has_snapshot := timeline_of(v)
		rundecide.follow_data(&s.follow, has_snapshot)
		pump(s, v)
		return true
	case .Outcome:
		worked := e.outcome.code == 0 || e.outcome.desktop.state == .Pending
		if rundecide.follow_outcome(&s.follow, e.outcome.ticket, worked) && s.posted_generation != s.generation {
			s.follow.known, s.follow.held = false, false
		}
		pump(s, v)
		return true
	case .Shown:
		changed := false
		if s.run == 0 {
			if data, ok := runs_screen.data_of(v); ok && len(data.rows) > 0 {
				changed = select_run(s, data.rows[0].number)
			}
		}
		follow_selection(s, v)
		return changed
	case .Hidden:
		rundecide.follow_want(&s.follow, 0)
		pump(s, v)
		return false
	case .Open_Key:
		if e.outcome.desktop.run != nil {
			return open_typed(s, v, e.outcome.desktop.run, e.outcome.desktop.key.stamp)
		}
		changed := select_run(s, e.open)
		follow_selection(s, v)
		return changed
	}
	return false
}

