#+test
#+build darwin
package tui

import "core:mem"
import "core:sync"
import "core:testing"
import "core:time"
import ui "../../vendor/neko"
import input "../terminalinput"
import tc "../tuicontrol"

@(private = "file")
INSPECT_WAIT :: 3 * time.Second

@(private = "file")
Inspect_Barrier_Test :: struct {
	entered, resume: sync.Sema,
	reads: int,
	stale_stopped: bool,
}

@(private = "file")
inspection_barrier :: proc(user: rawptr, stamp: tc.Inspect_Stamp, stop: Inspect_Stop, page: ^Inspect_Page) -> Inspect_Status {
	gate := (^Inspect_Barrier_Test)(user)
	gate.reads += 1
	if stamp.ticket == 1 {
		sync.sema_post(&gate.entered)
		if !sync.sema_wait_with_timeout(&gate.resume, INSPECT_WAIT) {return .Failed}
		gate.stale_stopped = inspect_stopped(stop)
		inspect_add(page, "superseded page")
	} else {
		inspect_add(page, "current page")
	}
	return .Ready
}

@(test)
inspection_worker_rejects_late_page_and_retains_pending_selection :: proc(t: ^testing.T) {
	gate: Inspect_Barrier_Test
	// lifetime: this test joins the worker before gate leaves its scope.
	v := Inspect_View{worker = {source = {&gate, inspection_barrier}}, stamp = {session = 1}}
	testing.expect_value(t, inspect_submit(&v.worker, v.stamp), Inspect_Submit.Disconnected)
	if !testing.expect(t, inspect_start(&v.worker)) {return}
	defer inspect_release(v.page)
	defer inspect_join(&v.worker)
	if !testing.expect(t, inspect_load(&v, .Agents)) {return}
	startup := time.tick_now()
	for v.pending && time.tick_since(startup) < INSPECT_WAIT {
		inspect_poll(&v, 1)
		if v.pending {time.sleep(time.Millisecond)}
	}
	if !testing.expect(t, !v.pending && sync.sema_wait_with_timeout(&gate.entered, INSPECT_WAIT)) {return}

	// One read in flight, one queued, one unsent. The last selection wins.
	inspect_load(&v, .Plugins)
	startup = time.tick_now()
	for v.pending && time.tick_since(startup) < INSPECT_WAIT {
		inspect_poll(&v, 2)
		if v.pending {time.sleep(time.Millisecond)}
	}
	if !testing.expect(t, !v.pending) {return}
	inspect_load(&v, .Workflows)
	inspect_poll(&v, 3)
	testing.expect(t, v.pending && v.page == nil)
	testing.expect_value(t, v.stamp.pane, tc.Inspect_Pane.Workflows)
	sync.sema_post(&gate.resume)
	when_started := time.tick_now()
	for v.loading && time.tick_since(when_started) < INSPECT_WAIT {
		inspect_poll(&v, 4)
		if v.loading {time.sleep(time.Millisecond)}
	}
	if !testing.expect(t, v.page != nil) {return}
	testing.expect_value(t, v.page.count, 1)
	testing.expect_value(t, v.page.rows[0].text, "current page")
	inspect_join(&v.worker)
	testing.expect_value(t, gate.reads, 2)
	testing.expect(t, gate.stale_stopped)
	testing.expect(t, !v.pending && !v.loading)
}

@(test)
inspection_page_failure_and_filter_keep_only_current_rows :: proc(t: ^testing.T) {
	page := Inspect_Page{allocator = mem.nil_allocator()}
	testing.expect(t, !inspect_add(&page, "unallocated"))
	testing.expect(t, page.allocation_failed && page.count == 0)

	page = {allocator = context.allocator}
	defer inspect_clear(&page)
	first := tc.inspect_key(.Note, number = 13)
	second := tc.inspect_key(.Note, number = 29)
	if !testing.expect(t, inspect_add(&page, "Wide 東京 é", first) && inspect_add(&page, "Another item", second)) {return}
	v := Inspect_View{stamp = {session = 1, ticket = 1, pane = .Work}, page = &page}
	pos := inspect_position(&v)
	pos.selected = first
	pos.filter_len = copy(pos.filter[:], "東京")
	inspect_rows(&v)
	testing.expect_value(t, v.count, 1)
	testing.expect_value(t, v.page.rows[v.visible[0]].target, first)
	s: ui.Screen
	defer ui.destroy(&s)
	if !testing.expect(t, ui.resize(&s, 18, 7)) {return}
	inspect_paint(&s, &v)
	testing.expect_value(t, v.count, 1)
	v.keys = {focus = .Edit}
	paste := "\x1b[200~q\x1b[201~"
	for b in transmute([]u8)paste {
		effect, key := input.nav_step(&v.keys, b, 50)
		testing.expect(t, inspect_turn(&v, effect, key) != .Quit)
	}
	testing.expect_value(t, input.draft(&v.keys), "q")
}

@(private = "file")
Inspect_Host_Test :: struct {
	opened, closed, drew: bool,
	on, off: bool,
	broken: bool,
}

@(private = "file")
inspect_test_open :: proc(user: rawptr) -> bool {
	h := (^Inspect_Host_Test)(user)
	h.opened = true
	return true
}

@(private = "file")
inspect_test_close :: proc(user: rawptr) -> bool {
	h := (^Inspect_Host_Test)(user)
	h.closed = true
	return true
}

@(private = "file")
inspect_test_write :: proc(user: rawptr, data: []byte) -> (int, bool) {
	h := (^Inspect_Host_Test)(user)
	switch string(data) {
	case PASTE_ON: h.on = true
	case PASTE_OFF: h.off = true
	}
	return len(data), false
}

@(test)
inspection_terminal_cleanup_on_eof_and_broken_output :: proc(t: ^testing.T) {
	cases := [2]bool{false, true}
	for broken in cases {
		fixture := Inspect_Host_Test{broken = broken}
		gate: Inspect_Barrier_Test
		h := Host{
			user = &fixture, open = inspect_test_open, close = inspect_test_close, write = inspect_test_write,
			size = proc(rawptr) -> (int, int, bool) {return 70, 12, true},
			now = proc(rawptr) -> i64 {return 1},
			read = proc(rawptr, []byte) -> (int, bool) {return 0, false},
			draw = proc(user: rawptr, s: ^ui.Screen) -> bool {
				f := (^Inspect_Host_Test)(user)
				f.drew = s.width == 70
				return !f.broken
			},
		}
		testing.expect(t, !run_inspect(h, {&gate, inspection_barrier}))
		testing.expect(t, fixture.opened && fixture.on && fixture.drew && fixture.off && fixture.closed)
		testing.expect_value(t, gate.reads, 0)
	}
}

@(private = "file")
Inspect_More_Test :: struct {
	start: time.Tick,
	resume: sync.Sema,
	next_input: string,
	requested_more, cleared, showed_next: bool,
}

@(private = "file")
inspect_test_has_line :: proc(s: ^ui.Screen, y: int, text: string) -> bool {
	row := s.current[y * s.width:][:s.width]
	for b, i in transmute([]u8)text {
		if row[i].n != 1 || row[i].bytes[0] != b {return false}
	}
	return row[len(text)].n == 0
}

@(test)
inspection_clears_filter_during_more_and_redraws_next_page :: proc(t: ^testing.T) {
	// lifetime: run_inspect joins its source reader before f leaves scope.
	f := Inspect_More_Test{start = time.tick_now(), next_input = "jjjjj\r"}
	h := Host{
		user = &f,
		open = proc(rawptr) -> bool {return true},
		close = proc(rawptr) -> bool {return true},
		write = proc(_: rawptr, data: []byte) -> (int, bool) {return len(data), false},
		size = proc(rawptr) -> (int, int, bool) {return 80, 8, true},
		now = proc(user: rawptr) -> i64 {
			return i64(time.tick_since((^Inspect_More_Test)(user).start) / time.Millisecond)
		},
		read = proc(user: rawptr, dst: []byte) -> (int, bool) {
			f := (^Inspect_More_Test)(user)
			if time.tick_since(f.start) >= INSPECT_WAIT {return 0, false}
			keys := f.next_input
			f.next_input = ""
			if keys == "" {time.sleep(time.Millisecond)}
			return copy(dst, keys), true
		},
		draw = proc(user: rawptr, s: ^ui.Screen) -> bool {
			f := (^Inspect_More_Test)(user)
			switch {
			case f.requested_more && !f.cleared && inspect_test_has_line(s, 1, "Reading"):
				f.cleared = true
				sync.sema_post(&f.resume)
			case f.cleared && inspect_test_has_line(s, 2, "> Version 3"):
				f.showed_next = true
				f.next_input = "q"
			case !f.requested_more && inspect_test_has_line(s, 2, "> More versions"):
				f.requested_more = true
				// The application processes these bytes together, before it
				// polls the worker again.
				f.next_input = "\r/\r"
			case !f.requested_more && inspect_test_has_line(s, 2, "> Version 4"):
				f.next_input = "/no matching version\r"
			}
			return true
		},
	}
	source := Inspect_Source{
		user = &f,
		read = proc(user: rawptr, stamp: tc.Inspect_Stamp, _: Inspect_Stop, page: ^Inspect_Page) -> Inspect_Status {
			if stamp.pane != .Workflows {return .Refused}
			switch stamp.cursor {
			case 0:
				inspect_add(page, "Version 4")
				inspect_add(page, "More versions", tc.inspect_key(.More), 4)
			case 4:
				f := (^Inspect_More_Test)(user)
				if !sync.sema_wait_with_timeout(&f.resume, INSPECT_WAIT) {return .Failed}
				inspect_add(page, "Version 3")
			case: return .Refused
			}
			return .Ready
		},
	}
	testing.expect(t, run_inspect(h, source))
	testing.expect(t, f.requested_more && f.cleared && f.showed_next)
}
