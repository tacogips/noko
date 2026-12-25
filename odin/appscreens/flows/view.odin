#+build darwin
// The screen on the main thread: the two lists, the package pane and input. It
// reads the snapshot, draws what is visible and keeps the selection and the two
// unanswered requests. No IO. Places come from areas_of, which drawing and
// input share.
package flows_screen

import "core:fmt"
import "core:math"
import "core:mem"

import appmodel "../../appmodel"
import appshell "../../appshell"
import flowcanvas "canvas"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
HEADER :: f32(64)
@(private)
PROBLEM_HEIGHT :: f32(32)
@(private)
ROW :: f32(44)
@(private)
LIST_WIDTH :: f32(320)
@(private)
LINE :: f32(24)

@(private)
KIND_WORKFLOW :: u8(1)
@(private)
KIND_PACKAGE :: u8(2)
@(private)
KIND_TAB :: u8(3)
@(private)
KIND_CONTROL :: u8(4)
@(private)
KIND_MAP :: u8(5)
@(private)
KIND_INSTALL :: u8(6)

@(private)
Tab :: enum u8 {
	Workflows,
	Packages,
}

@(private)
Control :: enum u8 {
	Left,
	Up,
	Down,
	Right,
	Out,
	In,
	Reset,
	Map,
}

@(private)
Show :: struct {
	ticket, key: u64, // ticket 0: no show is unanswered
}

@(private)
Install :: struct {
	ticket, key, serial: u64, // key 0: none; serial of the result at the post
	answered:            bool,
}

@(private)
Screen_State :: struct {
	tab:        Tab,
	lists:      [Tab]appshell.List,
	selected:   [Tab]u64, // keys, so that new rows do not move it; 0 none
	view:       flowcanvas.Viewport,
	hide_map:   bool,
	view_key:   u64, // the workflow the viewport belongs to
	view_world: flowcanvas.Size,
	show:       Show,
	install:    Install,
	full:       bool, // the hub refused a request
}

@(private)
screen_create :: proc(a: mem.Allocator) -> (rawptr, bool) {
	s, err := new(Screen_State, a)
	if err != nil {return nil, false}
	s.view = {zoom = 100}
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

// The problem above the list of the tab, "" when there is none.
@(private)
problem_line :: proc(s: ^Screen_State, v: ^appshell.View) -> string {
	if problem := appshell.view_problem(v); problem != "" {return problem}
	data, ok := data_of(v)
	if !ok {return ""}
	if s.tab == .Workflows {return data.notes[.Workflows].problem}
	if problem := data.notes[.Installed].problem; problem != "" {return problem}
	return data.notes[.Offered].problem
}

@(private)
Areas :: struct {
	tabs:          [Tab]ui.Rect,
	problem, list: ui.Rect,
	line, detail:  ui.Rect,
	controls:      [Control]ui.Rect,
	percent:       ui.Rect,
	canvas, strip: ui.Rect, // strip is empty while the map is hidden
	overview:      ui.Rect, // the map inside the strip
	foot_baseline: f32,
}

// Every size is clamped at 0, so a small window draws less and never fails.
@(private)
areas_of :: proc(s: ^Screen_State, v: ^appshell.View) -> (out: Areas) {
	area := v.area
	right := area.left + area.width
	bottom := area.top + area.height
	out.tabs[.Workflows] = {right - 264, area.top + 16, 120, 32}
	out.tabs[.Packages] = {right - 136, area.top + 16, 120, 32}
	list_width := min(LIST_WIDTH, area.width)
	top := area.top + HEADER
	out.problem = {area.left, top, list_width, 0}
	if problem_line(s, v) != "" {
		out.problem.height = PROBLEM_HEIGHT
		top += PROBLEM_HEIGHT
	}
	out.list = {area.left, top, list_width, max(bottom - top, 0)}
	out.line = {area.left + LIST_WIDTH, area.top + HEADER, 1, max(area.height - HEADER, 0)}
	out.detail = {area.left + LIST_WIDTH + 1, area.top + HEADER, max(area.width - LIST_WIDTH - 1, 0), max(area.height - HEADER, 0)}

	x := out.detail.left + 16
	y := area.top + 118
	widths := [Control]f32{.Left = 32, .Up = 32, .Down = 32, .Right = 32, .Out = 32, .In = 32, .Reset = 64, .Map = 88}
	for c in Control {
		if c == .In {
			// The percent text stands between − and +.
			out.percent = {x, y, 52, 28}
			x += 56
		}
		out.controls[c] = {x, y, widths[c], 28}
		x += widths[c] + 4
	}

	canvas_top := area.top + 152
	canvas_bottom := bottom - (28 if s.hide_map else 158)
	out.canvas = {out.detail.left, canvas_top, out.detail.width, max(canvas_bottom - canvas_top, 0)}
	if !s.hide_map {
		out.strip = {out.detail.left, canvas_top + out.canvas.height, out.detail.width, max(bottom - 28 - (canvas_top + out.canvas.height), 0)}
		out.overview = {right - 212, bottom - 150, 196, 114}
		if out.overview.left < out.detail.left || out.overview.top < out.strip.top {out.overview = {}}
	}
	out.foot_baseline = bottom - 9
	return
}

@(private)
workflow_index :: proc(data: ^Data, key: u64) -> (int, bool) {
	if key == 0 {return 0, false}
	for row, i in data.workflows {
		if row.key == key {return i, true}
	}
	return 0, false
}

@(private)
package_index :: proc(data: ^Data, key: u64) -> (int, bool) {
	if key == 0 {return 0, false}
	for row, i in data.packages {
		if row.key == key {return i, true}
	}
	return 0, false
}

// The graph of the selected workflow that can be drawn.
@(private)
drawable :: proc(s: ^Screen_State, data: ^Data) -> (^Graph, bool) {
	g := &data.graph
	if g.key == 0 || g.key != s.selected[.Workflows] || g.problem != "" || len(g.steps) == 0 {return nil, false}
	return g, true
}

@(private)
canvas_size :: proc(a: Areas) -> flowcanvas.Size {
	return {i64(a.canvas.width), i64(a.canvas.height)}
}

// Asks for the graph of the selection, one request at a time (I5).
@(private)
want_graph :: proc(s: ^Screen_State, v: ^appshell.View) {
	key := s.selected[.Workflows]
	data, ok := data_of(v)
	if !ok || key == 0 || s.show.ticket != 0 {return}
	if _, found := workflow_index(data, key); !found {return}
	stale := data.graph.key != key && s.show.key != key
	retry := data.graph.key == key && data.graph.problem != "" && s.show.key == 0
	if !stale && !retry {return}
	ticket, posted := appshell.view_post(v, VERB_SHOW, key)
	s.full = !posted
	if posted {s.show = {ticket = ticket, key = key}}
}

@(private)
entry_center :: proc(g: ^Graph) -> [2]i64 {
	if g.entry < 0 || g.entry >= len(g.steps) {return {}}
	p := g.steps[g.entry].place
	return {p.x + flowcanvas.NODE_W / 2, p.y + flowcanvas.NODE_H / 2}
}

// 100 % with the entry step in the middle.
@(private)
home_view :: proc(s: ^Screen_State, v: ^appshell.View, g: ^Graph) -> bool {
	size := canvas_size(areas_of(s, v))
	if size.w < 1 || size.h < 1 {return false}
	s.view = flowcanvas.center_on({zoom = 100}, entry_center(g), size, g.world)
	s.view_key, s.view_world = g.key, g.world
	return true
}

// Follows the data: a graph of another workflow starts at home, a changed world
// only limits the view again.
@(private)
follow_graph :: proc(s: ^Screen_State, v: ^appshell.View) {
	data, ok := data_of(v)
	if !ok {return}
	g, usable := drawable(s, data)
	if !usable {return}
	if g.key != s.view_key {
		_ = home_view(s, v, g)
		return
	}
	size := canvas_size(areas_of(s, v))
	if g.world != s.view_world && size.w > 0 && size.h > 0 {
		s.view = flowcanvas.pan_by(s.view, {}, size, g.world)
		s.view_world = g.world
	}
}

@(private)
select_workflow :: proc(s: ^Screen_State, v: ^appshell.View, key: u64) -> bool {
	if key == 0 {return false}
	// A click on the selected row is a retry.
	if key == s.selected[.Workflows] {s.show.key = 0}
	s.selected[.Workflows] = key
	want_graph(s, v)
	follow_graph(s, v)
	return true
}

@(private)
installing :: proc(s: ^Screen_State) -> bool {
	return s.install.key != 0
}

// The install ended once its outcome came and a newer result was published.
@(private)
settle_install :: proc(s: ^Screen_State, v: ^appshell.View) {
	if !installing(s) || !s.install.answered {return}
	data, ok := data_of(v)
	if ok && data.result.serial > s.install.serial {s.install = {}}
}

@(private)
post_install :: proc(s: ^Screen_State, v: ^appshell.View, offer: u64) -> bool {
	data, ok := data_of(v)
	if !ok || installing(s) || offer == 0 {return false}
	index, found := package_index(data, s.selected[.Packages])
	if !found {return false}
	row := &data.packages[index]
	if row.offer != offer || row.state != .Offered {return false}
	ticket, posted := appshell.view_post(v, VERB_INSTALL, offer)
	s.full = !posted
	if posted {s.install = {ticket = ticket, key = row.key, serial = data.result.serial}}
	return true
}

@(private)
count_text :: proc(out: []u8, data: ^Data, tab: Tab) -> string {
	if tab == .Workflows {
		n := len(data.workflows)
		return fmt.bprintf(out, "%d %s", n, "workflow" if n == 1 else "workflows")
	}
	// A search cut short keeps fewer rows than the maximum, and may keep none.
	if data.more_packages {return fmt.bprintf(out, "Showing %d packages. The list is incomplete.", len(data.packages))}
	installed, offered := 0, 0
	for &p in data.packages {
		if p.installed != "" {installed += 1}
		if p.offers > 0 {offered += 1}
	}
	return fmt.bprintf(out, "%d installed, %d offered. Cmd-R looks for new packages.", installed, offered)
}

@(private)
state_title :: proc "contextless" (s: Package_State) -> string {
	switch s {
	case .Offered: return "Offered"
	case .Installed: return "Installed"
	case .Other_Version: return "Other version"
	case .Ambiguous: return "Ambiguous"
	case .Unsupported: return "Unsupported"
	}
	return ""
}

@(private)
draw_row :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, list: ui.Rect, kind: u8, key: u64, index: int, left, right: string) {
	tab := s.tab
	r := appshell.list_row(&s.lists[tab], list, ROW, index)
	theme := v.theme
	color := theme.subtle if key != 0 && key == s.selected[tab] else ui.Color{}
	if key != 0 && key <= appshell.MAX_TARGET_KEY {
		appshell.frame_target(f, r, {kind, key}, color)
	}
	appshell.frame_label(f, left, .Body, r.left + 24, r.top + 27, r.width - 24 - 120, theme.ink)
	appshell.frame_label(f, right, .Small, r.left + r.width - 112, r.top + 27, 100, theme.ink_secondary)
}

@(private)
draw_list :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, list: ui.Rect) {
	count := len(data.workflows) if s.tab == .Workflows else len(data.packages)
	if count == 0 || !appshell.frame_push_clip(f, list) {return}
	first, end := appshell.list_range(&s.lists[s.tab], list, count, ROW)
	for i in first ..< end {
		if s.tab == .Workflows {
			row := &data.workflows[i]
			version: [32]u8
			draw_row(s, v, f, list, KIND_WORKFLOW, row.key, i, row.id, fmt.bprintf(version[:], "v%d", row.sequence))
		} else {
			row := &data.packages[i]
			draw_row(s, v, f, list, KIND_PACKAGE, row.key, i, row.name, state_title(row.state))
		}
	}
	appshell.frame_pop_clip(f)
}

@(private)
button :: proc(f: ^appshell.Frame, r: ui.Rect, t: appshell.Target, text: string, fill, ink: ui.Color) {
	appshell.frame_target(f, r, t, fill)
	appshell.frame_label(f, text, .Strong, r.left + 10, r.top + r.height / 2 + 5, r.width - 12, ink)
}

// The text of an empty or loading list, "" when there are rows.
@(private)
empty_text :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data, have: bool) -> string {
	problem := problem_line(s, v)
	if !have {return "" if problem != "" else "Loading…"}
	if s.tab == .Workflows {
		if len(data.workflows) > 0 {return ""}
		if data.notes[.Workflows].ready {return "No workflows yet. Add one with: noko workflow register FILE"}
		return "" if problem != "" else "Loading…"
	}
	if len(data.packages) > 0 {return ""}
	if text := no_packages_text(data); text != "" {return text}
	return "" if problem != "" else "Loading…"
}

// What a list without any package says, "" while the listings are not read. A
// list left empty by a cut search is not an empty registry.
@(private)
no_packages_text :: proc(data: ^Data) -> string {
	if data.more_packages {return "The list is incomplete: a registry offers more than one search returns."}
	if data.notes[.Installed].ready && data.notes[.Offered].ready {return "No packages. Add a registry with: noko package registry add"}
	return ""
}

@(private)
pane_line :: proc(f: ^appshell.Frame, x, width: f32, y: ^f32, text: string, style: appshell.Style, color: ui.Color) {
	if text == "" {return}
	appshell.frame_label(f, text, style, x, y^, width, color)
	y^ += LINE
}

@(private)
draw_package :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, a: Areas, p: ^Package) {
	theme := v.theme
	x := a.detail.left + 16
	width := max(a.detail.width - 32, 0)
	y := v.area.top + 86
	pane_line(f, x, width, &y, p.name, .Title, theme.ink)
	pane_line(f, x, width, &y, p.title, .Strong, theme.ink)
	pane_line(f, x, width, &y, p.description, .Body, theme.ink)
	text: [1200]u8
	versions := ""
	switch {
	case p.offered != "" && p.installed != "":
		versions = fmt.bprintf(text[:], "Offered %s, installed %s", p.offered, p.installed)
	case p.offered != "":
		versions = fmt.bprintf(text[:], "Offered %s", p.offered)
	case p.installed != "":
		versions = fmt.bprintf(text[:], "Installed %s", p.installed)
	}
	pane_line(f, x, width, &y, versions, .Body, theme.ink_secondary)
	for row in ([3][2]string{{"Workflows: ", p.workflows}, {"Needs: ", p.needs}, {"Tags: ", p.tags}}) {
		if row[1] == "" {continue}
		pane_line(f, x, width, &y, fmt.bprintf(text[:], "%s%s", row[0], row[1]), .Body, theme.ink_secondary)
	}
	y += 8
	sentence := ""
	switch {
	case installing(s) && s.install.key == p.key:
		sentence = fmt.bprintf(text[:], "Installing %s…", p.name)
	case p.state == .Offered && p.offer != 0:
		button(f, {x, y - 14, 140, 32}, {KIND_INSTALL, p.offer}, "Install", theme.pill, theme.ink_inverse)
		y += 32
	case p.state == .Offered:
		sentence = "Install is not available. Restart Noko."

	case p.state == .Installed:
		sentence = fmt.bprintf(text[:], "Run it with: noko package run %s --scope user", p.name)
	case p.state == .Other_Version:
		sentence = fmt.bprintf(text[:], "Update it with: noko package update %s --scope user", p.name)
	case p.state == .Ambiguous:
		sentence = fmt.bprintf(text[:], "More than one entry has this name. Use: noko package install %s --registry ID --scope user", p.name)
	case p.state == .Unsupported:
		sentence = "This package holds no workflow."
	}
	pane_line(f, x, width, &y, sentence, .Body, theme.ink)
	if data.result.key == p.key {
		color := theme.ink if data.result.code == .Done else theme.coral
		pane_line(f, x, width, &y, data.result.text, .Body, color)
	}
	if s.full {pane_line(f, x, width, &y, "Too many requests are waiting. Try again.", .Body, theme.coral)}
}

@(private)
screen_build :: proc(state: rawptr, v: ^appshell.View, f: ^appshell.Frame) {
	s := (^Screen_State)(state)
	theme := v.theme
	area := v.area
	a := areas_of(s, v)
	x := area.left + 24
	appshell.frame_label(f, "Workflows", .Title, x, area.top + 30, area.width - 48, theme.ink)
	data, ok := data_of(v)
	if ok {
		sub: [128]u8
		appshell.frame_label(f, count_text(sub[:], data, s.tab), .Small, x, area.top + 50, a.tabs[.Workflows].left - x - 16, theme.ink_secondary)
	}
	for tab in Tab {
		r := a.tabs[tab]
		button(f, r, {KIND_TAB, u64(tab)}, "Workflows" if tab == .Workflows else "Packages", theme.subtle if s.tab == tab else theme.surface, theme.ink)
	}
	if problem := problem_line(s, v); problem != "" {
		appshell.frame_label(f, problem, .Body, x, a.problem.top + 21, a.problem.width - 32, theme.coral)
	}
	appshell.frame_rect(f, a.line, theme.hairline)
	detail_x := a.detail.left + 16
	if ok {draw_list(s, v, f, data, a.list)}
	if text := empty_text(s, v, data, ok); text != "" {
		appshell.frame_label(f, text, .Body, detail_x, a.detail.top + 27, a.detail.width - 32, theme.ink_secondary)
		return
	}
	if !ok {return}
	if s.tab == .Workflows {
		draw_workflow(s, v, f, data, a)
		return
	}
	index, found := package_index(data, s.selected[.Packages])
	if found {draw_package(s, v, f, data, a, &data.packages[index])}
}

@(private)
clicked :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	t := e.target
	switch t.kind {
	case KIND_WORKFLOW:
		return select_workflow(s, v, t.key)
	case KIND_PACKAGE:
		changed := s.selected[.Packages] != t.key
		s.selected[.Packages] = t.key
		s.full = false
		return changed
	case KIND_TAB:
		if t.key > u64(Tab.Packages) {return false}
		changed := s.tab != Tab(t.key)
		s.tab = Tab(t.key)
		return changed
	case KIND_CONTROL:
		if t.key > u64(Control.Map) {return false}
		return control(s, v, Control(t.key))
	case KIND_MAP:
		return jump(s, v, e.point)
	case KIND_INSTALL:
		return post_install(s, v, t.key)
	}
	return false
}

@(private)
key_down :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	if e.key != window.KEY_UP && e.key != window.KEY_DOWN {return false}
	data, ok := data_of(v)
	if !ok {return false}
	count := len(data.workflows) if s.tab == .Workflows else len(data.packages)
	selected: Maybe(int)
	if s.tab == .Workflows {
		if i, found := workflow_index(data, s.selected[.Workflows]); found {selected = i}
	} else {
		if i, found := package_index(data, s.selected[.Packages]); found {selected = i}
	}
	// Arrow keys carry the Function and Numeric_Pad flags.
	modified := e.modifiers & {.Shift, .Control, .Option, .Command} != {}
	next, moved := appshell.list_step(selected, count, e.key, modified)
	if !moved {return false}
	key := data.workflows[next].key if s.tab == .Workflows else data.packages[next].key
	if key == 0 {return false}
	changed := s.selected[s.tab] != key
	if s.tab == .Workflows {
		// Arrows never retry: only a click does.
		if changed {changed = select_workflow(s, v, key)}
	} else {
		s.selected[.Packages] = key
		s.full = false
	}
	appshell.list_reveal(&s.lists[s.tab], areas_of(s, v).list, count, ROW, next)
	return changed
}

@(private)
scrolled :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	a := areas_of(s, v)
	count := len(data.workflows) if s.tab == .Workflows else len(data.packages)
	if appshell.list_scroll(&s.lists[s.tab], a.list, count, ROW, e) {return true}
	if s.tab != .Workflows || !ui.rect_contains(a.canvas, e.point) {return false}
	g, usable := drawable(s, data)
	if !usable || s.view.zoom <= 0 {return false}
	amount := e.dy if e.precise else e.dy * 40
	amount = -amount * 100 / f64(s.view.zoom)
	if math.is_nan(amount) || math.is_inf(amount) {return false}
	by := i64(math.round(clamp(amount, -1e6, 1e6)))
	before := s.view
	size := canvas_size(a)
	if size.w < 1 || size.h < 1 {return false}
	s.view = flowcanvas.pan_by(s.view, {0, by}, size, g.world)
	return s.view != before
}

@(private)
screen_event :: proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
	s := (^Screen_State)(state)
	switch e.kind {
	case .Click:
		return clicked(s, v, e)
	case .Scroll:
		return scrolled(s, v, e)
	case .Key:
		return key_down(s, v, e)
	case .Data:
		want_graph(s, v)
		follow_graph(s, v)
		settle_install(s, v)
		return true
	case .Outcome:
		ticket := e.outcome.ticket
		// An answered show clears only the ticket, so that a failing workflow is
		// not asked for in a loop.
		if ticket != 0 && ticket == s.show.ticket {s.show.ticket = 0}
		if ticket != 0 && ticket == s.install.ticket {
			s.install.answered = true
			// The source is not open: nothing was tried.
			if e.outcome.code == appmodel.CODE_UNSUPPORTED {s.install = {}}
		}
		settle_install(s, v)
		want_graph(s, v)
		return true
	case .Shown, .Hidden, .Open_Key:
		return false
	}
	return false
}
