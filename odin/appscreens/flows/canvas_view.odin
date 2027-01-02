#+build darwin
// The workflow detail: facts, controls, the canvas with its edges and steps, the
// overview map and the foot. No IO. Only what meets the canvas is drawn.
package flows_screen

import "core:fmt"

import appshell "../../appshell"
import flowcanvas "canvas"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private)
PAN_X :: i64(120)
@(private)
PAN_Y :: i64(90)

@(private)
control :: proc(s: ^Screen_State, v: ^appshell.View, c: Control) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	g, usable := drawable(s, data)
	if !usable {return false}
	if c == .Map {
		s.hide_map = !s.hide_map
		size := canvas_size(areas_of(s, v))
		if size.w > 0 && size.h > 0 {s.view = flowcanvas.pan_by(s.view, {}, size, g.world)}
		return true
	}
	size := canvas_size(areas_of(s, v))
	if size.w < 1 || size.h < 1 {return false}
	before := s.view
	switch c {
	case .Left: s.view = flowcanvas.pan_by(s.view, {-PAN_X, 0}, size, g.world)
	case .Right: s.view = flowcanvas.pan_by(s.view, {PAN_X, 0}, size, g.world)
	case .Up: s.view = flowcanvas.pan_by(s.view, {0, -PAN_Y}, size, g.world)
	case .Down: s.view = flowcanvas.pan_by(s.view, {0, PAN_Y}, size, g.world)
	case .Out: s.view = flowcanvas.zoom_by(s.view, -1, size, g.world)
	case .In: s.view = flowcanvas.zoom_by(s.view, 1, size, g.world)
	case .Reset: _ = home_view(s, v, g)
	case .Map:
	}
	return s.view != before
}

@(private)
jump :: proc(s: ^Screen_State, v: ^appshell.View, point: [2]f32) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	g, usable := drawable(s, data)
	a := areas_of(s, v)
	size := canvas_size(a)
	m := a.overview
	if !usable || s.hide_map || m.width < 1 || m.height < 1 || size.w < 1 || size.h < 1 {return false}
	at := [2]i64 {
		flowcanvas.map_point(i64(point.x - m.left), i64(m.width), g.world.w),
		flowcanvas.map_point(i64(point.y - m.top), i64(m.height), g.world.h),
	}
	before := s.view
	s.view = flowcanvas.center_on(s.view, at, size, g.world)
	return s.view != before
}

// World to canvas points.
@(private)
to_screen :: proc(s: ^Screen_State, canvas: ui.Rect, p: [2]i64) -> (x, y: f32) {
	return canvas.left + f32((p.x - s.view.pan.x) * s.view.zoom) / 100, canvas.top + f32((p.y - s.view.pan.y) * s.view.zoom) / 100
}

@(private)
scaled :: proc(s: ^Screen_State, value: i64) -> f32 {
	return f32(value * s.view.zoom) / 100
}

@(private)
meets :: proc(a, b: ui.Rect) -> bool {
	return a.left < b.left + b.width && b.left < a.left + a.width && a.top < b.top + b.height && b.top < a.top + a.height
}

@(private)
step_rect :: proc(s: ^Screen_State, canvas: ui.Rect, step: Step) -> ui.Rect {
	x, y := to_screen(s, canvas, {step.place.x, step.place.y})
	return {x, y, scaled(s, flowcanvas.NODE_W), scaled(s, flowcanvas.NODE_H)}
}

@(private)
kind_color :: proc(theme: ^appshell.Theme, kind: Step_Kind) -> ui.Color {
	switch kind {
	case .Agent: return theme.sky
	case .Reviewer, .Command, .Container, .Plugin, .Workflow, .Git, .Native, .Media: return theme.amber
	case .Fail: return theme.coral
	case .Text, .Pass, .Wait, .Data, .Records: return theme.emerald
	}
	return theme.emerald
}

@(private)
kind_title :: proc "contextless" (kind: Step_Kind) -> string {
	switch kind {
	case .Text: return "Text"
	case .Pass: return "Pass on"
	case .Fail: return "Stop with an error"
	case .Agent: return "Agent"
	case .Reviewer: return "Reviewer"
	case .Command: return "Command"
	case .Wait: return "Wait"
	case .Data: return "Data"
	case .Container: return "Container"
	case .Records: return "Records"
	case .Plugin: return "Plugin"
	case .Workflow: return "Workflow"
	case .Git: return "Git"
	case .Native: return "Native"
	case .Media: return "Media"
	}
	return ""
}

// The corners of an edge in canvas points, and their count.
@(private)
edge_points :: proc(s: ^Screen_State, canvas: ui.Rect, g: ^Graph, e: flowcanvas.Edge, out: ^[6][2]f32) -> int {
	corners: [6][2]i64
	n := flowcanvas.edge_path(g.steps[e.from].place, g.steps[e.to].place, e.back, &corners)
	for i in 0 ..< n {
		out[i].x, out[i].y = to_screen(s, canvas, corners[i])
	}
	return n
}

// Edges first, so that an edge passing behind a step is hidden by it. Returns how
// many meeting edges did not fit into the frame's rectangles.
@(private)
draw_edges :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, canvas: ui.Rect, g: ^Graph, visible_steps: int) -> (skipped: int) {
	theme := v.theme
	thick := max(f32(1.8) * f32(s.view.zoom) / 100, 1.2)
	// Keep room for the steps and the map.
	room := appshell.MAX_QUADS - f.quads - 2 * visible_steps - (len(g.steps) + 8)
	for e in g.edges {
		points: [6][2]f32
		n := edge_points(s, canvas, g, e, &points)
		low, high := points[0], points[0]
		for p in points[1:n] {
			low = {min(low.x, p.x), min(low.y, p.y)}
			high = {max(high.x, p.x), max(high.y, p.y)}
		}
		box := ui.Rect{low.x - thick / 2, low.y - thick / 2, high.x - low.x + thick, high.y - low.y + thick}
		if !meets(box, canvas) {continue}
		if n - 1 > room {
			skipped += 1
			continue
		}
		room -= n - 1
		color := theme.amber if e.back else theme.ink_muted
		for i in 0 ..< n - 1 {
			p, q := points[i], points[i + 1]
			if p == q {continue}
			piece := ui.Rect{min(p.x, q.x) - thick / 2, min(p.y, q.y) - thick / 2, abs(q.x - p.x) + thick, abs(q.y - p.y) + thick}
			appshell.frame_rect(f, piece, color)
		}
	}
	return
}

@(private)
draw_step :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, r: ui.Rect, g: ^Graph, index: int) {
	theme := v.theme
	step := g.steps[index]
	appshell.frame_rect(f, r, theme.surface)
	appshell.frame_rect(f, {r.left, r.top, 4, r.height}, kind_color(theme, step.kind))
	// Text keeps its size at every zoom.
	appshell.frame_label(f, step.name, .Body, r.left + 12, r.top + scaled(s, 26), r.width - 16, theme.ink)
	detail: [64]u8
	n := copy(detail[:], kind_title(step.kind))
	if index == g.entry {n += copy(detail[n:], " · start")}
	switch step.part {
	case .Worker: n += copy(detail[n:], " · worker")
	case .Join: n += copy(detail[n:], " · join")
	case .Plain:
	}
	appshell.frame_label(f, string(detail[:n]), .Small, r.left + 12, r.top + scaled(s, 46), r.width - 16, theme.ink_secondary)
}

@(private)
draw_map :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, a: Areas, g: ^Graph) {
	theme := v.theme
	m := a.overview
	if s.hide_map || m.width < 1 || m.height < 1 || g.world.w < 1 || g.world.h < 1 {return}
	appshell.frame_target(f, m, {KIND_MAP, 0}, theme.subtle)
	sx := m.width / f32(g.world.w)
	sy := m.height / f32(g.world.h)
	for step in g.steps {
		mark := ui.Rect {
			m.left + f32(step.place.x) * sx,
			m.top + f32(step.place.y) * sy,
			max(f32(flowcanvas.NODE_W) * sx, 6),
			max(f32(flowcanvas.NODE_H) * sy, 4),
		}
		appshell.frame_rect(f, mark, kind_color(theme, step.kind))
	}
	size := canvas_size(a)
	left, width := flowcanvas.map_frame(s.view.pan.x, size.w, s.view.zoom, g.world.w, i64(m.width))
	top, height := flowcanvas.map_frame(s.view.pan.y, size.h, s.view.zoom, g.world.h, i64(m.height))
	x, y := m.left + f32(left), m.top + f32(top)
	w, h := f32(width), f32(height)
	appshell.frame_rect(f, {x, y, w, 2}, theme.ink)
	appshell.frame_rect(f, {x, y + h - 2, w, 2}, theme.ink)
	appshell.frame_rect(f, {x, y, 2, h}, theme.ink)
	appshell.frame_rect(f, {x + w - 2, y, 2, h}, theme.ink)
}

@(private)
draw_controls :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, a: Areas) {
	theme := v.theme
	labels := [Control]string {
		.Left = "←", .Up = "↑", .Down = "↓", .Right = "→", .Out = "−", .In = "+", .Reset = "Reset",
		.Map = "Show map" if s.hide_map else "Hide map",
	}
	for c in Control {
		button(f, a.controls[c], {KIND_CONTROL, u64(c)}, labels[c], theme.subtle, theme.ink)
	}
	percent: [16]u8
	appshell.frame_label(f, fmt.bprintf(percent[:], "%d%%", s.view.zoom), .Small, a.percent.left + 8, a.percent.top + 18, a.percent.width, theme.ink_secondary)
}

@(private)
draw_workflow :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, a: Areas) {
	theme := v.theme
	x := a.detail.left + 16
	width := max(a.detail.width - 32, 0)
	index, found := selected_index(s, data, .Workflows)
	if !found {
		appshell.frame_label(f, "Select a workflow to see its steps.", .Body, x, a.detail.top + 27, width, theme.ink_secondary)
		return
	}
	row := &data.workflows[index]
	appshell.frame_label(f, row.id, .Title, x, v.area.top + 86, width, theme.ink)
	g, usable := drawable(s, data)
	facts: [96]u8
	text := fmt.bprintf(facts[:], "Version %d", row.sequence)
	if usable {
		n := len(g.steps)
		text = fmt.bprintf(facts[:], "Version %d, %d %s", row.sequence, n, "step" if n == 1 else "steps")
	}
	starved := data.starved == row.key
	// A graph read earlier stays drawn while a newer read waits for memory.
	noted: [128]u8
	if starved && usable {text = fmt.bprintf(noted[:], "%s. %s", text, NO_MEMORY)}
	appshell.frame_label(f, text, .Small, x, v.area.top + 104, width, theme.ink_secondary)
	if !usable {
		if s.full {
			appshell.frame_label(f, "Too many requests are waiting. Try again.", .Body, x, a.canvas.top + 27, width, theme.coral)
		} else if starved {
			appshell.frame_label(f, NO_MEMORY, .Body, x, a.canvas.top + 27, width, theme.coral)
		} else if data.graph.key == row.key && data.graph.row_sequence == row.sequence && data.graph.problem != "" {
			appshell.frame_label(f, data.graph.problem, .Body, x, a.canvas.top + 27, width, theme.coral)
		} else {
			appshell.frame_label(f, "Loading…", .Body, x, a.canvas.top + 27, width, theme.ink_secondary)
		}
		return
	}
	// A resize brings no data: the view is fitted before it is drawn.
	fit_view(s, v, g)
	draw_controls(s, v, f, a)

	visible_steps := 0
	for step in g.steps {
		if meets(step_rect(s, a.canvas, step), a.canvas) {visible_steps += 1}
	}
	skipped := 0
	if appshell.frame_push_clip(f, a.canvas) {
		skipped = draw_edges(s, v, f, a.canvas, g, visible_steps)
		for step, i in g.steps {
			r := step_rect(s, a.canvas, step)
			if meets(r, a.canvas) {draw_step(s, v, f, r, g, i)}
		}
		appshell.frame_pop_clip(f)
	}
	draw_map(s, v, f, a, g)
	if skipped > 0 {
		note: [64]u8
		line := fmt.bprintf(note[:], "%d %s not drawn.", skipped, "connection is" if skipped == 1 else "connections are")
		at_x, at_y := x, a.strip.top + 27
		if s.hide_map {
			last := a.controls[.Map]
			at_x, at_y = last.left + last.width + 16, last.top + 18
		}
		appshell.frame_label(f, line, .Small, at_x, at_y, max(a.overview.left - at_x - 16, 200) if !s.hide_map else 200, theme.coral)
	}
	// No advice while the switch is known only for another version.
	if data.graph.unsure {return}
	foot: [256]u8
	command := ""
	if data.graph.active {
		command = fmt.bprintf(foot[:], "Run it with: noko run %s", row.id)
	} else {
		command = fmt.bprintf(foot[:], "Switched off. Switch it on with: noko workflow activate %s", row.id)
	}
	appshell.frame_label(f, command, .Small, x, a.foot_baseline, width, theme.ink_secondary)
}
