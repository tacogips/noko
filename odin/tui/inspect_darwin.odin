#+build darwin
package tui

import "core:c"
import "core:sys/posix"
import "core:time"
import ui "../../vendor/neko"
import tty "../../vendor/neko/tty"
import input "../terminalinput"
import tc "../tuicontrol"

@(private)
INSPECT_NAMES := [tc.Inspect_Pane]string{
	.Menu = "Inspection", .Agents = "Agents and mesh", .Activity = "Activity",
	.Plugins = "Plugins", .Settings = "Settings", .Work = "Tasks and knowledge",
	.Workflows = "Workflows",
}

@(private)
Inspect_Position :: struct {
	subject, selected: tc.Inspect_Key,
	cursor, selected_cursor: i64,
	list: ui.List,
	filter: [input.MAX_TEXT]u8,
	filter_len: int,
}

@(private)
Inspect_View :: struct {
	worker: Inspect_Worker,
	stamp: tc.Inspect_Stamp,
	page: ^Inspect_Page,
	status: Inspect_Status,
	poll_at: i64,
	pending, disconnected, loading: bool,
	root: ui.List,
	panes: [tc.Inspect_Pane]Inspect_Position,
	stack: [8]Inspect_Position,
	depth: int,
	keys: input.State,
	visible: [INSPECT_ROWS]int,
	count: int,
}

@(private)
inspect_position :: proc(v: ^Inspect_View) -> ^Inspect_Position {
	if v.depth == 0 {return &v.panes[v.stamp.pane]}
	return &v.stack[v.depth - 1]
}

@(private)
inspect_load :: proc(v: ^Inspect_View, pane: tc.Inspect_Pane) -> bool {
	pos := inspect_position(v)
	if pane != v.stamp.pane {pos = &v.panes[pane]}
	if !tc.inspect_request(&v.stamp, pane, pos.subject, pos.cursor) {return false}
	inspect_invalidate(&v.worker, v.stamp)
	inspect_release(v.page)
	v.page = nil
	v.count = 0
	v.loading = pane != .Menu
	v.pending = v.loading
	v.keys = {}
	v.poll_at = 0
	return true
}

@(private)
inspect_rows :: proc(v: ^Inspect_View) {
	v.count = 0
	if v.page == nil {return}
	pos := inspect_position(v)
	query := string(pos.filter[:pos.filter_len])
	picked := -1
	for i in 0 ..< v.page.count {
		row := &v.page.rows[i]
		if query != "" && row.target.kind != .More && !input.row_matches(query, row.text) {continue}
		if pos.selected.kind != .None && pos.selected == row.target && pos.selected_cursor == row.cursor {
			picked = v.count
		}
		v.visible[v.count] = i
		v.count += 1
	}
	if picked >= 0 {pos.list.selected = picked}
	pos.list.selected = clamp(pos.list.selected, 0, max(0, v.count - 1))
}

@(private)
inspect_poll :: proc(v: ^Inspect_View, now: i64) -> bool {
	redraw := false
	if v.poll_at != 0 && now >= v.poll_at && !v.loading && !v.disconnected {
		// Re-evaluate quota freshness against the same typed sample. Keep the
		// current page until its replacement or an explicit selection change.
		v.poll_at = 0
		if tc.inspect_request(&v.stamp, v.stamp.pane, v.stamp.subject, 0) {
			inspect_invalidate(&v.worker, v.stamp)
			v.pending = true
		}
	}
	if v.pending && !v.disconnected {
		switch inspect_submit(&v.worker, v.stamp) {
		case .Queued: v.pending = false
		case .Full:
		case .Disconnected:
			v.disconnected = true
			redraw = true
		}
	}
	result := inspect_take(&v.worker)
	if result.stamp.ticket == 0 {return redraw}
	if !tc.inspect_current(v.stamp, result.stamp) {
		inspect_release(result.page)
		return redraw
	}
	inspect_release(v.page)
	v.page = result.page
	v.status = .Failed
	if v.page != nil {v.status = v.page.status}
		v.loading = false
	if v.stamp.subject.kind == .Quota && now < max(i64) - 1000 {
		v.poll_at = now + 1000
	}
	if v.status == .Removed || v.status == .Refused {
		pos := inspect_position(v)
		pos.cursor = 0
		pos.selected = {}
		pos.list = {}
		if v.stamp.pane == .Workflows {
			v.stack = {}
			v.depth = 0
			v.panes[.Workflows].cursor = 0
			v.panes[.Workflows].subject = {}
			v.panes[.Workflows].selected = {}
			v.panes[.Workflows].list = {}
		}
	}
	inspect_rows(v)
	return true
}

@(private)
inspect_turn :: proc(v: ^Inspect_View, effect: input.Effect, key: input.Nav_Key) -> Turn {
	pane := v.stamp.pane
	if effect == .Quit {return .Quit}
	if effect == .Fail {return .Fail}
	if effect == .Refresh && pane != .Menu {
		if v.disconnected {v.disconnected = !inspect_start(&v.worker)}
		return .Redraw if inspect_load(v, pane) else .Fail
	}
	if pane == .Menu {
		switch key {
		case .Open:
			return .Redraw if inspect_load(v, tc.Inspect_Pane(v.root.selected + 1)) else .Fail
		case .Back: return .Same
		case .Other:
		}
		if effect == .Up || effect == .Down {
			v.root.selected = clamp(v.root.selected + (1 if effect == .Down else -1), 0, len(INSPECT_NAMES) - 2)
			return .Redraw
		}
		// The fixed menu does not have a filter.
		if v.keys.focus == .Edit {v.keys = {}}
		return .Same
	}
	pos := inspect_position(v)
	// Inspection submits an empty filter to show the whole page. The
	// shared decoder reports empty Enter as a notice for receipt searches.
	if effect == .Find || (effect == .Redraw && v.keys.notice == .Empty_Find) {
		pos.filter_len = copy(pos.filter[:], input.draft(&v.keys))
		v.keys = {}
		inspect_rows(v)
		return .Redraw
	}
	if effect == .Up || effect == .Down {
		pos.list.selected = clamp(pos.list.selected + (1 if effect == .Down else -1), 0, max(0, v.count - 1))
		if v.page != nil && v.count > 0 {
			row := &v.page.rows[v.visible[pos.list.selected]]
			pos.selected, pos.selected_cursor = row.target, row.cursor
		}
		return .Redraw
	}
	switch key {
	case .Back:
		if v.depth == 0 {return .Redraw if inspect_load(v, .Menu) else .Fail}
		v.depth -= 1
		return .Redraw if inspect_load(v, pane) else .Fail
	case .Open:
		if v.page == nil || v.count == 0 {return .Same}
		row := v.page.rows[v.visible[pos.list.selected]]
		if row.target.kind == .None {return .Same}
		pos.selected, pos.selected_cursor = row.target, row.cursor
		if row.target.kind == .More {
			pos.cursor = row.cursor
			if row.target.identity != {} {pos.subject.identity = row.target.identity}
			pos.selected, pos.list = {}, {}
		} else {
			if v.depth == len(v.stack) {return .Same}
			v.stack[v.depth] = {subject = row.target, cursor = row.cursor}
			v.depth += 1
		}
		return .Redraw if inspect_load(v, pane) else .Fail
	case .Other:
	}
	return .Redraw if effect == .Redraw else .Same
}

@(private)
inspect_loop :: proc(h: Host, v: ^Inspect_View) -> bool {
	screen: ui.Screen
	defer ui.destroy(&screen)
	buf: [64]u8
	redraw := true
	for {
		if inspect_poll(v, h.now(h.user)) {redraw = true}
		width, height, ok := h.size(h.user)
		if !ok {return false}
		if redraw || width != screen.width || height != screen.height {
			if !ui.resize(&screen, width, height) {return false}
			inspect_paint(&screen, v)
			if !h.draw(h.user, &screen) {return false}
			redraw = false
		}
		n, read_ok := h.read(h.user, buf[:])
		if !read_ok || n < 0 || n > len(buf) {return false}
		now := h.now(h.user)
		for i in -1 ..< n {
			effect: input.Effect
			key: input.Nav_Key
			if i < 0 {
				effect, key = input.nav_tick(&v.keys, now)
			} else {
				effect, key = input.nav_step(&v.keys, buf[i], now)
			}
			switch inspect_turn(v, effect, key) {
			case .Same:
			case .Redraw: redraw = true
			case .Quit: return true
			case .Fail: return false
			}
		}
	}
}

// One terminal owner. A session owns its slots until the last reader joins.
run_inspect :: proc(h: Host, source: Inspect_Source) -> bool {
	v := Inspect_View{worker = {source = source}, stamp = {session = 1}}
	v.disconnected = !inspect_start(&v.worker)
	defer inspect_join(&v.worker)
	defer inspect_release(v.page)
	if !h.open(h.user) {return false}
	ok := send(h, PASTE_ON)
	if ok {ok = inspect_loop(h, &v)}
	disabled := send(h, PASTE_OFF)
	closed := h.close(h.user)
	return ok && disabled && closed
}

@(private)
inspect_live_read :: proc(user: rawptr, dst: []u8) -> (int, bool) {
	poll := posix.pollfd{fd = posix.STDIN_FILENO, events = {.IN}}
	ready := posix.poll(&poll, 1, 100)
	if ready < 0 {return 0, posix.errno() == .EINTR}
	if ready == 0 {return 0, true}
	if .IN not_in poll.revents {return 0, false}
	n := posix.read(posix.STDIN_FILENO, raw_data(dst), c.size_t(len(dst)))
	if n < 0 {return 0, posix.errno() == .EINTR}
	return int(n), n > 0
}

inspect_available :: tty.available

inspect_main :: proc(source: Inspect_Source) -> bool {
	if !tty.available() {return false}
	live := Live{start = time.tick_now()}
	// lifetime: live is on this stack until run_inspect has restored the host.
	return run_inspect({
		user = &live, open = live_open, write = live_write, size = live_size,
		read = inspect_live_read, draw = live_draw, now = live_now, close = live_close,
	}, source)
}
