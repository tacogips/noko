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
BAR :: appshell.BAR_HEIGHT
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

@(private)
ALL_PARTS :: bit_set[Part]{.Topics, .Board, .Agents}

// A part that is still being read for the first time, so that its absence of
// rows says nothing yet.
@(private)
pending :: proc(data: ^Data, parts: bit_set[Part]) -> bool {
	for part in parts {
		if part not_in data.known && data.problems[part] == "" {return true}
	}
	return false
}

// The rows a build reads go through these two, so that a test sees every one.
@(private)
topic_at :: proc(s: ^Screen_State, data: ^Data, index: int) -> ^Topic_Row {
	when ODIN_TEST {s.draws += 1}
	return &data.topics[index]
}

@(private)
line_at :: proc(s: ^Screen_State, row: ^Topic_Row, index: int) -> Line {
	when ODIN_TEST {s.draws += 1}
	return row.lines[index]
}

// "3 topics, 1 open task, 2 agents working". A count that rests on a part which
// was never read is left out, and the number of topics is marked with "+".
@(private)
totals_text :: proc(buffer: []u8, data: ^Data) -> string {
	b := strings.builder_from_bytes(buffer)
	all := data.known == ALL_PARTS
	more := "" if all else "+"
	if data.total_topics > MAX_TOPIC_ROWS {
		fmt.sbprintf(&b, "Showing %d of %d%s topics", MAX_TOPIC_ROWS, data.total_topics, more)
		return strings.to_string(b)
	}
	if all || data.total_topics > 0 {
		fmt.sbprintf(&b, "%d%s %s", data.total_topics, more, plural(data.total_topics, "topic", "topics") if all else "topics")
	}
	if .Board in data.known {
		if strings.builder_len(b) > 0 {strings.write_string(&b, ", ")}
		fmt.sbprintf(&b, "%d open %s", data.open, plural(data.open, "task", "tasks"))
	}
	if .Agents in data.known {
		if strings.builder_len(b) > 0 {strings.write_string(&b, ", ")}
		fmt.sbprintf(&b, "%d %s working", len(data.working), plural(len(data.working), "agent", "agents"))
	}
	return strings.to_string(b)
}

// "3 open, 2 working, paused"; zero counts and "active" are left out. Only a
// board that was read can say that there is no open task.
@(private)
topic_small :: proc(buffer: []u8, row: ^Topic_Row, known: bit_set[Part]) -> string {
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
		if .Board in known {
			strings.write_string(&b, "no open tasks" if row.pinned else "No open tasks")
		} else {
			strings.write_string(&b, "tasks not read yet" if row.pinned else "Tasks not read yet")
		}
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
BUTTON_PAD :: f32(16)

@(private)
draw_topic :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, area: ui.Rect, row: ^Topic_Row, index: int, known: bit_set[Part]) {
	r := appshell.list_row(&s.topics, area, TOPIC_ROW, index)
	theme := v.theme
	color := theme.subtle if row.key != 0 && row.key == s.topic else ui.Color{}
	if row.key != 0 {
		appshell.frame_target(f, r, {KIND_TOPIC, row.key}, color)
	}
	appshell.frame_label(f, row.title, .Strong, r.left + 16, r.top + 19, r.width - 24, theme.ink)
	text: [128]u8
	appshell.frame_label(f, topic_small(text[:], row, known), .Small, r.left + 16, r.top + 36, r.width - 24, theme.ink_secondary)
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
	older := ", older agent tasks are not shown" if data.more_agents && s.disclosed.want.ticket == 0 else ""
	state := life_name(row.life)
	if !row.listed {
		state = "not in the topic store" if .Topics in data.known else "topic store not read"
	}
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
		// In a header narrower than the button it would cover the topic list, so
		// it is left out.
		if appshell.frame_push_clip(f, head) {
			switch edit_verb(row) {
			case VERB_PAUSE:
				appshell.frame_button(f, place, {KIND_PAUSE, row.key}, "Pause topic", BUTTON_PAD, theme.subtle, theme.ink)
			case VERB_RESUME:
				appshell.frame_button(f, place, {KIND_RESUME, row.key}, "Resume topic", BUTTON_PAD, theme.subtle, theme.ink)
			case:
			}
			appshell.frame_pop_clip(f)
		}
	}
	list := topic_lines_area(s, v, data, row)
	if draw_disclosure(s, v, f, data, row, list) {return}
	if len(row.lines) == 0 {
		// Lines come from the board and the agent tasks. Unless both were read
		// and are current there is nothing to claim; a problem has its line.
		hint := ""
		current := appshell.view_problem(v) == "" && data.problems[.Board] == "" && data.problems[.Agents] == ""
		if data.known >= {.Board, .Agents} && current {
			hint = "No tasks yet. Add one with: noko board create --topic <slug> --title <title>"
		} else if pending(data, {.Board, .Agents}) {
			hint = "Loading tasks…"
		}
		if hint != "" {
			appshell.frame_label(f, hint, .Body, list.left + 24, list.top + 21, list.width - 48, theme.ink_secondary)
		}
		return
	}
	if appshell.frame_push_clip(f, list) {
		first, end := appshell.list_range(&s.lines, list, len(row.lines), LINE_ROW)
		when MUTANT == "prefix_scan" {
			// The same picture at a cost that grows with the scroll position.
			for i in 0 ..< first {_ = line_at(s, row, i)}
		}
		for i in first ..< end {
			draw_line(s, v, f, list, data, line_at(s, row, i), i)
		}
		appshell.frame_pop_clip(f)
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
	if armed(s) {
		prompt := appshell.Prompt {
			question = string(s.prompt[:s.prompt_n]),
			yes = "Yes, cancel",
			// Exactly where "Cancel task" was, so a second click keeps the task.
			keep = "Keep running",
			yes_to = {KIND_YES, s.confirm.run},
			keep_to = {KIND_KEEP, s.confirm.run},
		}
		if appshell.frame_confirm(f, theme, bar, prompt) {s.prompt_drawn = s.confirm.run}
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
		if s.confirm.phase == .Sent && s.picked == (Picked{.Agent, s.confirm.run}) {
			shown = "Cancelling…"
		} else if found && line.kind == .Task {
			task := &data.tasks[line.value]
			shown = fmt.bprintf(text[:], "%s, %s, %s", task.title, group_title(line.group), task.public)
		} else if found && line.kind == .Agent {
			agent := &data.agents[line.value]
			last := agent.reason if agent.reason != "" else agent.working_dir
			if s.disclosed.want.ticket == 0 {
				shown = fmt.bprintf(text[:], "%s, %s, %s", agent.id, state_text(agent), last)
			}
		}
	}
	appshell.frame_label(f, shown, .Body, x, baseline, right.left - x - 16, theme.ink)
	if found && line.kind == .Agent && s.confirm.phase != .Sent {
		agent := &data.agents[line.value]
		if can_cancel(agent) && appshell.frame_push_clip(f, bar) {
			appshell.frame_button(f, right, {KIND_CANCEL, agent.key}, "Cancel task", BUTTON_PAD, theme.pill, theme.ink_inverse)
			appshell.frame_pop_clip(f)
		}
	}
}

@(private)
draw_body :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, notice: Work_Notice, work_open_button: bool) {
	theme := v.theme
	area := v.area
	x := area.left + 24
	width := area.width - 48
	appshell.frame_label(f, "Topics", .Title, x, area.top + 30, width, theme.ink)
	data, ok := data_of(v)
	problem := problem_of(v)
	if notice != .None {
		subtitle := width
		if work_open_button {subtitle -= WORK_OPEN_WIDTH + 12}
		appshell.frame_label(f, work_text(notice, subtitle < 260), .Small,
			x, area.top + 50, subtitle, theme.ink_secondary)
	} else if ok {
		sub: [128]u8
		if text := totals_text(sub[:], data); text != "" {
			appshell.frame_label(f, text, .Small, x, area.top + 50, width, theme.ink_secondary)
		}
	}
	if problem != "" {
		appshell.frame_label(f, problem, .Body, x, area.top + HEADER + 21, width, theme.coral)
	}
	list := topic_area(v)
	if !ok || (len(data.topics) == 0 && data.loading) {
		if ok || problem == "" {
			appshell.frame_label(f, "Loading topics…", .Body, x, list.top + 27, width, theme.ink_secondary)
		}
	} else if len(data.topics) == 0 && (data.known != ALL_PARTS || problem != "") {
		// Unread, or kept from before a failure: "no topics" would be a guess.
	} else if len(data.topics) == 0 {
		appshell.frame_label(f, "No topics yet. Create one with: noko topic create <slug>", .Body, x, list.top + 27, width, theme.ink_secondary)
	} else {
		if appshell.frame_push_clip(f, list) {
			first, end := appshell.list_range(&s.topics, list, len(data.topics), TOPIC_ROW)
			when MUTANT == "prefix_scan" {
				for i in 0 ..< first {_ = topic_at(s, data, i)}
			}
			for i in first ..< end {
				draw_topic(s, v, f, list, topic_at(s, data, i), i, data.known)
			}
			appshell.frame_pop_clip(f)
		}
		if row, selected := selected_row(s, data); selected {
			draw_detail(s, v, f, data, row)
		}
	}
}

@(private)
screen_build :: proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {
	s := (^Screen_State)(state)
	s.prompt_drawn, s.work_drawn = 0, 0
	work, _ := work_observe(s, v)
	if work_body(s, v, f, work) {return}
	if appshell.frame_push_above_bar(f, v.area) {
		draw_body(s, v, f, work_notice(s, v, work), work != nil)
		appshell.frame_pop_clip(f)
	}
	draw_bar(s, v, f)
}
