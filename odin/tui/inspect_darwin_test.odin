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
