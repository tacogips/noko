#+build darwin
// Drawing. Only the visible rows of the two lists are read, and the selected
// rows are the ones resolve found, so a build costs time in proportion to the
// visible rows (T8).
package topics_screen

import "core:fmt"
import "core:strings"

import appshell "../../appshell"
import delegate "../../delegate"
import tp "../../topics"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private)
HEADER :: f32(64)
@(private)
PROBLEM_HEIGHT :: f32(32)
@(private)
BAR :: f32(56)
@(private)
TOPIC_WIDTH :: f32(300)
@(private)
TOPIC_ROW :: f32(44)
@(private)
DETAIL :: f32(56)
@(private)
LINE_ROW :: f32(32)
@(private)
BUTTON :: f32(140)

// The screen's problem, else the first part that is not current.
@(private)
problem_of :: proc(v: ^appshell.View) -> string {
	if text := appshell.view_problem(v); text != "" {return text}
	data, ok := data_of(v)
	if !ok {return ""}
	for text in data.problems {
		if text != "" {return text}
	}
	return ""
}

@(private)
top_of :: proc(v: ^appshell.View) -> f32 {
	return HEADER + PROBLEM_HEIGHT if problem_of(v) != "" else HEADER
}

@(private)
topic_area :: proc(v: ^appshell.View) -> ui.Rect {
	top := top_of(v)
	return {v.area.left, v.area.top + top, TOPIC_WIDTH, max(v.area.height - top - BAR, 0)}
}

@(private)
detail_area :: proc(v: ^appshell.View) -> ui.Rect {
	return {v.area.left + TOPIC_WIDTH, v.area.top + top_of(v), max(v.area.width - TOPIC_WIDTH, 0), DETAIL}
}

@(private)
lines_area :: proc(v: ^appshell.View) -> ui.Rect {
	top := top_of(v) + DETAIL
	return {v.area.left + TOPIC_WIDTH, v.area.top + top, max(v.area.width - TOPIC_WIDTH, 0), max(v.area.height - top - BAR, 0)}
}

@(private)
plural :: proc "contextless" (n: int, one, many: string) -> string {
	return one if n == 1 else many
}

@(private)
life_name :: proc "contextless" (life: tp.Lifecycle) -> string {
	switch life {
	case .Active: return "active"
	case .Paused: return "paused"
	case .Snoozed: return "snoozed"
	case .Settled: return "settled"
	case .Archived: return "archived"
	}
	return ""
}

// "3 open, 2 working, paused"; zero counts and "active" are left out.
@(private)
topic_small :: proc(buffer: []u8, row: ^Topic_Row) -> string {
	b := strings.builder_from_bytes(buffer)
	if row.pinned {strings.write_string(&b, "Pinned, ")}
	start := strings.builder_len(b)
	if row.open > 0 {fmt.sbprintf(&b, "%d open", row.open)}
	if row.working > 0 {
		if strings.builder_len(b) > start {strings.write_string(&b, ", ")}
		fmt.sbprintf(&b, "%d working", row.working)
	}
	if row.listed && row.life != .Active {
		if strings.builder_len(b) > start {strings.write_string(&b, ", ")}
		strings.write_string(&b, life_name(row.life))
	}
	if strings.builder_len(b) == start {
		strings.write_string(&b, "no open tasks" if row.pinned else "No open tasks")
	}
	return strings.to_string(b)
}

// "45 s", "12 min" or "3 h 5 min".
@(private)
elapsed_text :: proc(buffer: []u8, ms: i64) -> string {
	seconds := max(ms, 0) / 1000
	if seconds < 60 {return fmt.bprintf(buffer, "%d s", seconds)}
	if seconds < 3600 {return fmt.bprintf(buffer, "%d min", seconds / 60)}
	return fmt.bprintf(buffer, "%d h %d min", seconds / 3600, seconds / 60 % 60)
}

@(private)
state_text :: proc "contextless" (a: ^Agent_Row) -> string {
	if a.lost {return "Owner lost"}
	if a.cancelling && working(a) {return "Cancelling"}
	return delegate.state_name(a.state)
}

@(private)
state_color :: proc(theme: ^appshell.Theme, a: ^Agent_Row) -> ui.Color {
	if a.lost {return theme.coral}
	switch a.state {
	case .Queued: return theme.amber
	case .Starting, .Running: return theme.sky
	case .Completed: return theme.emerald
	case .Failed_Error: return theme.coral
	case .Truncated, .Cancelled, .Unknown: return theme.ink_muted
	}
	return theme.ink_muted
}

@(private)
button :: proc(f: ^appshell.Frame, r: ui.Rect, t: appshell.Target, text: string, fill, ink: ui.Color) -> bool {
	before := f.label_count
	added := appshell.frame_target(f, r, t, fill)
	appshell.frame_label(f, text, .Strong, r.left + 16, r.top + 21, r.width - 24, ink)
	return added && f.label_count > before
}

@(private)
draw_topic :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect, row: ^Topic_Row, index: int) {
	r := appshell.list_row(&s.topics, area, TOPIC_ROW, index)
	theme := v.theme
	color := theme.subtle if row.key != 0 && row.key == s.topic else ui.Color{}
	if row.key != 0 {
		appshell.frame_target(f, r, {KIND_TOPIC, row.key}, color)
	}
	appshell.frame_label(f, row.title, .Strong, r.left + 16, r.top + 19, r.width - 24, theme.ink)
	text: [128]u8
	appshell.frame_label(f, topic_small(text[:], row), .Small, r.left + 16, r.top + 36, r.width - 24, theme.ink_secondary)
}

@(private)
draw_line :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect, data: ^Data, line: Line, index: int) {
	r := appshell.list_row(&s.lines, area, LINE_ROW, index)
	theme := v.theme
	baseline := r.top + 21
	if line.kind == .Header {
		appshell.frame_label(f, group_title(line.group), .Strong, r.left + 24, baseline, 180, theme.ink)
		count: [24]u8
		appshell.frame_label(f, fmt.bprintf(count[:], "%d", line.value), .Small, r.left + 214, baseline, 80, theme.ink_secondary)
		return
	}
	key := line_key(data, line)
	color := theme.subtle if key != 0 && line.kind == s.picked.kind && key == s.picked.key else ui.Color{}
	if key != 0 {
		appshell.frame_target(f, r, {KIND_TASK if line.kind == .Task else KIND_AGENT, key}, color)
	}
	if line.kind == .Task {
		task := &data.tasks[line.value]
		appshell.frame_label(f, task.title, .Body, r.left + 24, baseline, r.width - 24 - 100, theme.ink)
		if task.kind == .Folder || task.kind == .Project {
			label := "folder" if task.kind == .Folder else "project"
			appshell.frame_label(f, label, .Small, r.left + r.width - 90, baseline, 80, theme.ink_secondary)
		}
		return
	}
	agent := &data.agents[line.value]
	appshell.frame_label(f, delegate.agent_name(agent.agent), .Body, r.left + 24, baseline, 110, theme.ink)
	appshell.frame_label(f, agent.working_dir, .Small, r.left + 144, baseline, r.width - 144 - 230, theme.ink_secondary)
	appshell.frame_label(f, state_text(agent), .Body, r.left + r.width - 220, baseline, 130, state_color(theme, agent))
	time: [32]u8
	appshell.frame_label(f, elapsed_text(time[:], agent.elapsed_ms), .Small, r.left + r.width - 80, baseline, 72, theme.ink_secondary)
}

@(private)
draw_detail :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, row: ^Topic_Row) {
	theme := v.theme
	head := detail_area(v)
	room := head.width - 24 - 16 - BUTTON - 8
	appshell.frame_label(f, row.title, .Strong, head.left + 24, head.top + 24, room, theme.ink)
	text: [200]u8
	older := ", older agent tasks are not shown" if data.more_agents else ""
	state := life_name(row.life) if row.listed else "not in the topic store"
	appshell.frame_label(
		f,
		fmt.bprintf(text[:], "%s, %s%s", row.id, state, older),
		.Small,
		head.left + 24,
		head.top + 44,
		room,
		theme.ink_secondary,
	)
	if row.listed && row.key != 0 && s.edit_ticket == 0 {
		place := ui.Rect{head.left + head.width - 16 - BUTTON, head.top + 12, BUTTON, 32}
		switch row.life {
		case .Active:
			button(f, place, {KIND_EDIT, row.key}, "Pause topic", theme.subtle, theme.ink)
		case .Paused, .Snoozed:
			button(f, place, {KIND_EDIT, row.key}, "Resume topic", theme.subtle, theme.ink)
		case .Settled, .Archived:
		}
	}
	list := lines_area(v)
	if len(row.lines) == 0 {
		appshell.frame_label(
			f,
			"No tasks yet. Add one with: noko board create --topic <slug> --title <title>",
			.Body,
			list.left + 24,
			list.top + 21,
			list.width - 48,
			theme.ink_secondary,
		)
		return
	}
	if appshell.frame_push_clip(f, list) {
		first, end := appshell.list_range(&s.lines, list, len(row.lines), LINE_ROW)
		for i in first ..< end {
			draw_line(s, v, f, list, data, row.lines[i], i)
		}
		appshell.frame_pop_clip(f)
	}
}

@(private)
draw_bar :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	bar := ui.Rect{v.area.left, v.area.top + max(v.area.height - BAR, 0), v.area.width, BAR}
	appshell.frame_rect(f, bar, theme.surface)
	right := ui.Rect{bar.left + bar.width - 16 - BUTTON, bar.top + 12, BUTTON, 32}
	left := ui.Rect{right.left - 8 - BUTTON, right.top, BUTTON, 32}
	x := bar.left + 24
	baseline := bar.top + 33
	if armed(s) {
		before := f.label_count
		appshell.frame_label(f, string(s.prompt[:s.prompt_n]), .Strong, x, baseline, left.left - x - 16, theme.ink)
		asked := f.label_count > before
		yes := button(f, left, {KIND_YES, s.confirm.run}, "Yes, cancel", theme.coral, theme.ink_inverse)
		// Exactly where "Cancel task" was, so a second click keeps the task.
		keep := button(f, right, {KIND_KEEP, s.confirm.run}, "Keep running", theme.subtle, theme.ink)
		if asked && yes && keep {s.prompt_drawn = s.confirm.run}
		return
	}
	data, ok := data_of(v)
	line: Line
	found := false
	if ok && s.picked_line >= 0 {
		if row, selected := selected_row(s, data); selected && s.picked_line < len(row.lines) {
			line, found = row.lines[s.picked_line], true
		}
	}
	text: [600]u8
	shown := string(s.note[:s.note_n])
	if s.note_n == 0 {
		if s.confirm.phase == .Sent {
			shown = "Cancelling…"
		} else if found && line.kind == .Task {
			task := &data.tasks[line.value]
			shown = fmt.bprintf(text[:], "%s, %s, %s", task.title, group_title(line.group), task.public)
		} else if found && line.kind == .Agent {
			agent := &data.agents[line.value]
			last := agent.reason if agent.reason != "" else agent.working_dir
			shown = fmt.bprintf(text[:], "%s, %s, %s", agent.id, state_text(agent), last)
		}
	}
	appshell.frame_label(f, shown, .Body, x, baseline, right.left - x - 16, theme.ink)
	if found && line.kind == .Agent && s.confirm.phase != .Sent {
		agent := &data.agents[line.value]
		if can_cancel(agent) {
			button(f, right, {KIND_CANCEL, agent.key}, "Cancel task", theme.pill, theme.ink_inverse)
		}
	}
}

@(private)
screen_build :: proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {
	s := (^Screen_State)(state)
	s.prompt_drawn = 0
	theme := v.theme
	area := v.area
	x := area.left + 24
	width := area.width - 48
	appshell.frame_label(f, "Topics", .Title, x, area.top + 30, width, theme.ink)
	data, ok := data_of(v)
	problem := problem_of(v)
	if ok {
		sub: [128]u8
		text: string
		if data.total_topics > MAX_TOPIC_ROWS {
			text = fmt.bprintf(sub[:], "Showing %d of %d topics", MAX_TOPIC_ROWS, data.total_topics)
		} else {
			text = fmt.bprintf(
				sub[:],
				"%d %s, %d open %s, %d %s working",
				data.total_topics,
				plural(data.total_topics, "topic", "topics"),
				data.open,
				plural(data.open, "task", "tasks"),
				len(data.working),
				plural(len(data.working), "agent", "agents"),
			)
		}
		appshell.frame_label(f, text, .Small, x, area.top + 50, width, theme.ink_secondary)
	}
	if problem != "" {
		appshell.frame_label(f, problem, .Body, x, area.top + HEADER + 21, width, theme.coral)
	}
	list := topic_area(v)
	if !ok || (len(data.topics) == 0 && data.loading) {
		if ok || problem == "" {
			appshell.frame_label(f, "Loading topics…", .Body, x, list.top + 27, width, theme.ink_secondary)
		}
	} else if len(data.topics) == 0 && data.problems[.Topics] != "" {
		// The problem line says why; "no topics" would be a guess.
	} else if len(data.topics) == 0 {
		appshell.frame_label(f, "No topics yet. Create one with: noko topic create <slug>", .Body, x, list.top + 27, width, theme.ink_secondary)
	} else {
		if appshell.frame_push_clip(f, list) {
			first, end := appshell.list_range(&s.topics, list, len(data.topics), TOPIC_ROW)
			for i in first ..< end {
				draw_topic(s, v, f, list, &data.topics[i], i)
			}
			appshell.frame_pop_clip(f)
		}
		if row, selected := selected_row(s, data); selected {
			draw_detail(s, v, f, data, row)
		}
	}
	draw_bar(s, v, f)
}
