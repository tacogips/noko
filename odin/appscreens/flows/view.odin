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
	posted:      u64, // the ticket that asked for key
}

@(private)
Install :: struct {
	ticket, key, serial: u64, // key 0: none; serial of the result at the post
	answered:            bool,
}

@(private)
Screen_State :: struct {
	tab:        Tab,
	authoring: bool,
	catalog:   Catalog_Controls,
	author_modal: bool,
	author_pending: u64,
	lists:      [Tab]appshell.List,
	selected:   [Tab]u64, // keys, so that new rows do not move it; 0 none
	at:         [Tab]int, // where selected was; true only while its row is there
	visits:     int, // list rows looked at, counted in tests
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
	s.catalog.allocator = a
	return s, true
}

@(private)
screen_destroy :: proc(state: rawptr, a: mem.Allocator) {
	s := (^Screen_State)(state)
	clear_catalog_editor(&s.catalog)
	free(s, a)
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

// Counts the list rows this screen looks at: a frame, a scroll step and an arrow
// look at the visible ones and a few more.
@(private)
visit :: proc(s: ^Screen_State) {
	when ODIN_TEST {s.visits += 1}
}

@(private)
row_count :: proc(data: ^Data, tab: Tab) -> int {
	return len(data.workflows) if tab == .Workflows else len(data.packages)
}

@(private)
row_key :: proc(s: ^Screen_State, data: ^Data, tab: Tab, i: int) -> u64 {
	visit(s)
	return data.workflows[i].key if tab == .Workflows else data.packages[i].key
}

// The row of the selection, without a search.
@(private)
selected_index :: proc(s: ^Screen_State, data: ^Data, tab: Tab) -> (int, bool) {
	key, i := s.selected[tab], s.at[tab]
	if key == 0 || i < 0 || i >= row_count(data, tab) || row_key(s, data, tab, i) != key {return 0, false}
	return i, true
}

// Finds the selections again in new rows. Only a publication pays for a search.
@(private)
reindex :: proc(s: ^Screen_State, data: ^Data) {
	for tab in Tab {
		if s.selected[tab] == 0 {continue}
		if _, found := selected_index(s, data, tab); found {continue}
		s.at[tab] = -1
		for i in 0 ..< row_count(data, tab) {
			if row_key(s, data, tab, i) == s.selected[tab] {
				s.at[tab] = i
				break
			}
		}
	}
}

// The index of a clicked row: among the visible ones, and anywhere only when the
// click is of an older frame. -1: it is gone.
@(private)
clicked_index :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data, tab: Tab, key: u64) -> int {
	count := row_count(data, tab)
	if count == 0 || key == 0 {return -1}
	first, end := appshell.list_range(&s.lists[tab], areas_of(s, v).list, count, ROW)
	for i in first ..< end {
		if row_key(s, data, tab, i) == key {return i}
	}
	for i in 0 ..< count {
		if row_key(s, data, tab, i) == key {return i}
	}
	return -1
}

// The graph of the selected workflow that can be drawn: its own, and of the
// version the row shows.
@(private)
drawable :: proc(s: ^Screen_State, data: ^Data) -> (^Graph, bool) {
	g := &data.graph
	if g.key == 0 || g.key != s.selected[.Workflows] || g.problem != "" || len(g.steps) == 0 {return nil, false}
	i, found := selected_index(s, data, .Workflows)
	if !found || data.workflows[i].sequence != g.row_sequence {return nil, false}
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
	if _, found := selected_index(s, data, .Workflows); !found {return}
	stale := data.graph.key != key && s.show.key != key
	retry := data.graph.key == key && data.graph.problem != "" && s.show.key == 0
	if !stale && !retry {return}
	ticket, posted := appshell.view_post(v, VERB_SHOW, key)
	s.full = !posted
	if posted {s.show = {ticket = ticket, key = key, posted = ticket}}
}

// Forgets a request the reader no longer has, so that the row is asked for again
// once it is there: the row left the list, or a good read made after the request
// was served does not want it, which also covers a removal and return between
// two turns. Before such a read the publication of the request is only pending.
@(private)
retire_show :: proc(s: ^Screen_State, v: ^appshell.View) {
	data, ok := data_of(v)
	if !ok || s.show.key == 0 || !data.notes[.Workflows].ready {return}
	if _, found := selected_index(s, data, .Workflows); !found {
		s.show.key = 0
		return
	}
	if s.show.ticket != 0 || appshell.view_problem(v) != "" || appshell.view_acted(v) < s.show.posted {return}
	if data.wanted != s.show.key {s.show.key = 0}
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

// Fits the view to a graph and the canvas as they are now: a graph of another
// workflow starts at home, else only the pan is limited again. Without a canvas
// nothing moves, and the next build that has one does it.
@(private)
fit_view :: proc(s: ^Screen_State, v: ^appshell.View, g: ^Graph) {
	if g.key != s.view_key {
		_ = home_view(s, v, g)
		return
	}
	size := canvas_size(areas_of(s, v))
	if size.w < 1 || size.h < 1 {return}
	s.view = flowcanvas.pan_by(s.view, {}, size, g.world)
	s.view_world = g.world
}

// Follows the data.
@(private)
follow_graph :: proc(s: ^Screen_State, v: ^appshell.View) {
	data, ok := data_of(v)
	if !ok {return}
	g, usable := drawable(s, data)
	if usable {fit_view(s, v, g)}
}

@(private)
select_workflow :: proc(s: ^Screen_State, v: ^appshell.View, key: u64, index: int) -> bool {
	if key == 0 {return false}
	// A click on the selected row is a retry.
	if key == s.selected[.Workflows] {s.show.key = 0}
	s.selected[.Workflows], s.at[.Workflows] = key, index
	want_graph(s, v)
	follow_graph(s, v)
	return true
}

@(private)
installing :: proc(s: ^Screen_State) -> bool {
	return s.install.key != 0
}

// The install ended once its outcome came and a newer result was published with
// both listings tried since. Until then no other install is admitted, so that
// none takes the place of the listings still to be read.
@(private)
settle_install :: proc(s: ^Screen_State, v: ^appshell.View) {
	if !installing(s) || !s.install.answered {return}
	data, ok := data_of(v)
	if ok && data.result.serial > s.install.serial && data.result.relisted {s.install = {}}
}

@(private)
post_install :: proc(s: ^Screen_State, v: ^appshell.View, offer: u64) -> bool {
	// A target stays in the scene until the next build: after a change of tab the
	// button of the earlier frame is not on screen any more.
	if s.tab != .Packages || !appshell.view_presented(v) {return false}
	data, ok := data_of(v)
	if !ok || installing(s) || offer == 0 {return false}
	index, found := selected_index(s, data, .Packages)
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
	return fmt.bprintf(out, "%d installed, %d offered. Cmd-R looks for new packages.", data.installed, data.offered)
}

@(private)
state_title :: proc "contextless" (s: Package_State) -> string {
	switch s {
	case .Offered: return "Offered"
	case .Installed: return "Installed"
	case .Other_Version: return "Other version"
	case .Ambiguous: return "Ambiguous"
	case .Unsupported: return "Unsupported"
	case .Unindexed: return "Browse only"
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
	when MUTANT == "prefix_scan" {
		// The same picture at a cost that grows with the scroll position.
		for i in 0 ..< first {_ = row_key(s, data, s.tab, i)}
	}
	for i in first ..< end {
		visit(s)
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

@(private)
NO_PACKAGES :: "No packages. Check your local user registries, then press Cmd-R to refresh."

// What a list without any package says, "" while the listings are not read. A
// list left empty by a cut search is not an empty registry.
@(private)
no_packages_text :: proc(data: ^Data) -> string {
	if data.more_packages {return "The list is incomplete: a registry offers more than one search returns."}
	if data.notes[.Installed].ready && data.notes[.Offered].ready {return NO_PACKAGES}
	return ""
}

@(private)
pane_line :: proc(f: ^appshell.Frame, x, width: f32, y: ^f32, text: string, style: appshell.Style, color: ui.Color) {
	if text == "" {return}
	appshell.frame_label(f, text, style, x, y^, width, color)
	y^ += LINE
}

@(private)
UNRESOLVED_OFFER :: "The source of this offer is unclear. Cmd-R looks again."

@(private)
NO_INDEX :: "Browse only: its registry has no registry-index.json."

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
	// A committed install that warned: the pane says so, and advises nothing
	// that assumes the install is in order.
	result := &data.result
	warned := result.key == p.key && result.code == .Done && result.warning_at > 0 && !superseded(s, result)
	sentence := ""
	switch {
	case installing(s) && s.install.key == p.key && data.result.serial <= s.install.serial:
		sentence = fmt.bprintf(text[:], "Installing %s…", p.name)
	case p.state == .Offered && installing(s) && s.install.key == p.key:
		// The result is up and says it all: only the listings are still read.
	case p.state == .Offered && installing(s):
		// One install at a time: a button here could not do anything.
		sentence = "Wait for the current install to finish."
	case p.state == .Offered && p.offer != 0:
		_ = appshell.frame_button(f, {x, y - 14, 140, 32}, {KIND_INSTALL, p.offer}, "Install", 10, theme.pill, theme.ink_inverse)
		y += 32
	case p.state == .Offered:
		sentence = "Install is not available. Restart Noko."

	case warned && (p.state == .Installed || p.state == .Other_Version):
		// The warning below is the news; running or updating is not advised.
	case p.state == .Installed:
		sentence = fmt.bprintf(text[:], "Run it with: noko package run %s --scope user", p.name)
	case p.state == .Other_Version:
		// An update reopens the installed source, which need not be this offer.
		sentence = fmt.bprintf(text[:], "An update follows the installed source, which may differ: noko package update %s --scope user", p.name)
	case p.state == .Ambiguous && p.offers > 1:
		// The command takes the first match of the name in the registry. The
		// condition is in front, so that a cut line cannot lose it.
		pane_line(f, x, width, &y, "More than one entry has this name.", .Body, theme.ink)
		sentence = fmt.bprintf(text[:], "Only if a registry has one such entry: noko package install %s --registry ID --scope user", p.name)
	case p.state == .Ambiguous:
		// One listed row without one source: not a duplicate, and nothing to install.
		sentence = UNRESOLVED_OFFER
	case p.state == .Unindexed:
		sentence = NO_INDEX
	case p.state == .Unsupported:
		sentence = "This screen installs only workflow packages."
	}
	pane_line(f, x, width, &y, sentence, .Body, theme.ink)
	if data.result.key == p.key {draw_result(s, v, f, data, x, width, &y)}
	if s.full {pane_line(f, x, width, &y, "Too many requests are waiting. Try again.", .Body, theme.coral)}
	// Below everything else: a source line must not move the button.
	if p.registry != "" {
		pane_line(f, x, width, &y, fmt.bprintf(text[:], "Registry: %s, %s", p.registry, p.root), .Body, theme.ink_secondary)
	}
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
	if appshell.view_authoring_enabled(v) {
		button(f, {a.tabs[.Workflows].left - 100, area.top + 16, 92, 32}, {KIND_TAB, 2},
			"Author", theme.subtle if s.authoring else theme.surface, theme.ink)
	}
	if s.authoring {
		if problem := appshell.view_problem(v); problem != "" {
			author_label(f, v, 72, problem)
			return
		}
		if ok {author_build(v, f, &data.author)}
		if s.full {author_label(f, v, 762, "The action queue is busy.")}
		return
	}
	if problem := problem_line(s, v); problem != "" {
		appshell.frame_label(f, problem, .Body, x, a.problem.top + 21, a.problem.width - 32, theme.coral)
	}
	appshell.frame_rect(f, a.line, theme.hairline)
	detail_x := a.detail.left + 16
	if ok {draw_list(s, v, f, data, a.list)}
	text := empty_text(s, v, data, ok)
	if text != "" && !(s.tab == .Workflows && s.catalog.open && catalog_runtime_available(v)) {appshell.frame_label(f, text, .Body, detail_x, a.detail.top + 27, a.detail.width - 32, theme.ink_secondary)}
	if !ok {return}
	if s.tab == .Workflows {
		if catalog_runtime_available(v) {
			if s.catalog.open {
				desktop_controls_build(s, v, f, data, a)
				return
			}
			button(f, {a.detail.left + max(a.detail.width - 150, 0), a.detail.top + 8, 134, 28}, {KIND_DESKTOP, u64(Desktop_Control.Open)},
				"Catalog actions", theme.subtle, theme.ink)
		}
		if text == "" {draw_workflow(s, v, f, data, a)}
		return
	}
	if index, found := selected_index(s, data, .Packages); found {
		draw_package(s, v, f, data, a, &data.packages[index])
		return
	}
	// The selected row left the list. What its install said stays, below the
	// line of an empty list.
	key := s.selected[.Packages]
	if key == 0 || data.result.key != key {return}
	y := a.detail.top + 27 + LINE
	draw_result(s, v, f, data, detail_x, max(a.detail.width - 32, 0), &y)
}

// The last result is of this row and from before the install of it that is under
// way: it says nothing about that one.
@(private)
superseded :: proc(s: ^Screen_State, result: ^Result) -> bool {
	return installing(s) && result.key == s.install.key && result.serial <= s.install.serial
}

@(private)
draw_result :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, x, width: f32, y: ^f32) {
	result := &data.result
	if superseded(s, result) {return}
	color := v.theme.ink if result.code == .Done else v.theme.coral
	// A warning at the end of a long sentence would be lost to the ellipsis, so
	// it has a line of its own, after the space that joins the two.
	at := result.warning_at
	if at <= 0 || at >= len(result.text) {
		pane_line(f, x, width, y, result.text, .Body, color)
		return
	}
	pane_line(f, x, width, y, result.text[:at - 1], .Body, color)
	pane_line(f, x, width, y, result.text[at:], .Body, v.theme.coral)
}

@(private)
clicked :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	t := e.target
	switch t.kind {
	case KIND_WORKFLOW:
		// A row stays in the scene until the next build: after a change of tab it
		// is not on screen any more. Its own tab keeps clicks between builds.
		if s.tab != .Workflows || s.catalog.ticket != 0 {return false}
		data, ok := data_of(v)
		if !ok || !select_workflow(s, v, t.key, clicked_index(s, v, data, .Workflows, t.key)) {return false}
		if s.catalog.stamp != {} {desktop_sync_view(s, v)}
		return true
	case KIND_PACKAGE:
		if s.tab != .Packages {return false}
		data, ok := data_of(v)
		if !ok {return false}
		changed := s.selected[.Packages] != t.key
		s.selected[.Packages], s.at[.Packages] = t.key, clicked_index(s, v, data, .Packages, t.key)
		s.full = false
		return changed
	case KIND_TAB:
		if t.key == 2 && appshell.view_authoring_enabled(v) {
			s.authoring = true
			return true
		}
		if t.key > u64(Tab.Packages) {return false}
		changed := s.authoring || s.tab != Tab(t.key)
		s.authoring = false
		s.tab = Tab(t.key)
		return changed
	case KIND_CONTROL:
		// The canvas of the earlier frame is not on screen on the other tab.
		if s.tab != .Workflows || t.key > u64(Control.Map) {return false}
		return control(s, v, Control(t.key))
	case KIND_MAP:
		if s.tab != .Workflows {return false}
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
	count := row_count(data, s.tab)
	selected: Maybe(int)
	if i, found := selected_index(s, data, s.tab); found {selected = i}
	// Arrow keys carry the Function and Numeric_Pad flags.
	modified := e.modifiers & {.Shift, .Control, .Option, .Command} != {}
	next, moved := appshell.list_step(selected, count, e.key, modified)
	if !moved {return false}
	key := row_key(s, data, s.tab, next)
	if key == 0 {return false}
	changed := s.selected[s.tab] != key
	if s.tab == .Workflows {
		// Arrows never retry: only a click does.
		if changed {changed = select_workflow(s, v, key, next)}
	} else {
		s.selected[.Packages], s.at[.Packages] = key, next
		s.full = false
	}
	revealed := appshell.list_reveal(&s.lists[s.tab], areas_of(s, v).list, count, ROW, next)
	return changed || revealed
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
		if s.author_modal || s.catalog.modal {return false}
		if e.target.kind == KIND_DESKTOP {return !s.authoring && catalog_click(s, v, e)}
		if s.authoring && e.target.kind != KIND_TAB {return author_click(s, v, e)}
		return clicked(s, v, e)
	case .Scroll:
		if s.authoring {return false}
		return scrolled(s, v, e)
	case .Key:
		if s.authoring || s.catalog.ticket != 0 || s.catalog.modal {return false}
		changed := key_down(s, v, e)
		if changed && s.catalog.stamp != {} {desktop_sync_view(s, v)}
		return changed
	case .Data:
		if data, ok := data_of(v); ok {reindex(s, data)}
		if s.catalog.stamp != {} {desktop_sync_view(s, v)}
		retire_show(s, v)
		want_graph(s, v)
		follow_graph(s, v)
		settle_install(s, v)
		return true
	case .Outcome:
		ticket := e.outcome.ticket
		if ticket != 0 && ticket == s.catalog.ticket {
			s.catalog.ticket = 0
			if e.outcome.desktop.state == .Stale {
				s.catalog.key = {}
				s.catalog.local_message = "The catalog selection changed. Review it again."
			}
		}
		if ticket == s.author_pending {s.author_pending = 0}
		// An answered show clears only the ticket, so that a failing workflow is
		// not asked for in a loop.
		if ticket != 0 && ticket == s.show.ticket {s.show.ticket = 0}
		if ticket != 0 && ticket == s.install.ticket {
			s.install.answered = true
			// The source is not open: nothing was tried.
			if e.outcome.code == appmodel.CODE_UNSUPPORTED {s.install = {}}
		}
		settle_install(s, v)
		retire_show(s, v)
		want_graph(s, v)
		return true
	case .Shown, .Hidden, .Open_Key:
		return false
	}
	return false
}
