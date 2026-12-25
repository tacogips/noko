package consumer

// Public behaviour of the run list of `noko tui`: the pure decisions, the key
// decoding and whole sessions against a recording host and a fake run store.
// Expected screens are literals from docs/migration/noko-tui-list.md.

import "core:mem"
import "core:strings"
import "core:testing"
import ui "../../../vendor/neko"
import host "../../../odin/runhost"
import runhome "../../../odin/runhome"
import rs "../../../odin/runstate"
import input "../../../odin/terminalinput"
import tc "../../../odin/tuicontrol"
import tui "../../../odin/tui"

Row :: struct {
	using mark: tc.Run_Mark,
	tag:        int,
}

rows_of :: proc(numbers: ..u64) -> (rows: [dynamic]Row) {
	for n in numbers {append(&rows, Row{mark = {n = n}, tag = int(n) * 10})}
	return
}

@(test)
selection_follows_the_run :: proc(t: ^testing.T) {
	old := rows_of(2, 1)
	defer delete(old)
	s := tc.Runs{selected = 1}

	grown := rows_of(3, 2, 1)
	defer delete(grown)
	tc.runs_adopt(&s, old[:], grown[:])
	testing.expect_value(t, s.selected, u64(1))
	testing.expect_value(t, tc.runs_index(s, grown[:]), 2)

	shrunk := rows_of(3, 2)
	defer delete(shrunk)
	tc.runs_adopt(&s, grown[:], shrunk[:])
	testing.expect_value(t, s.selected, u64(2))

	before := rows_of(4, 3, 1)
	defer delete(before)
	after := rows_of(4, 1)
	defer delete(after)
	s = {selected = 3}
	tc.runs_adopt(&s, before[:], after[:])
	testing.expect_value(t, s.selected, u64(1))

	tc.runs_adopt(&s, after[:], []Row{})
	testing.expect_value(t, s.selected, u64(0))
	testing.expect_value(t, tc.runs_index(s, []Row{}), -1)
}

@(test)
adopt_keeps_what_was_read :: proc(t: ^testing.T) {
	old := []Row{{mark = {n = 2, class = .Settled, stale = true}, tag = 77}, {mark = {n = 1, class = .Moving}, tag = 88}}
	fresh := []Row{{mark = {n = 3}}, {mark = {n = 2}}, {mark = {n = 1}}}
	s := tc.Runs{selected = 2}
	tc.runs_adopt(&s, old, fresh)
	testing.expect_value(t, fresh[0], Row{mark = {n = 3, class = .Unread}})
	testing.expect_value(t, fresh[1], old[0])
	testing.expect_value(t, fresh[2], old[1])
}

@(test)
poll_reads_only_moving_rows :: proc(t: ^testing.T) {
	rows := []Row{
		{mark = {n = 4, class = .Moving}},
		{mark = {n = 3, class = .Settled}},
		{mark = {n = 2, class = .Unread}},
		{mark = {n = 1, class = .Moving}},
	}
	s := tc.Runs{selected = 4}
	testing.expect(t, tc.runs_poll(&s, rows, 0, 2, 2000))
	testing.expect(t, rows[0].stale)
	testing.expect(t, !rows[1].stale && !rows[2].stale && !rows[3].stale)

	rows[0].stale = false
	testing.expect(t, !tc.runs_poll(&s, rows, 0, 2, 3999))
	testing.expect(t, !rows[0].stale)
	testing.expect(t, tc.runs_poll(&s, rows, 0, 2, 4000))
	testing.expect(t, rows[0].stale)

	late := max(u64) - 10
	s.poll_at = 0
	testing.expect(t, tc.runs_poll(&s, rows, 0, 2, late))
	testing.expect_value(t, s.poll_at, max(u64))
	testing.expect(t, !tc.runs_poll(&s, rows, 0, 2, late))
}

@(test)
open_run_is_read_alone :: proc(t: ^testing.T) {
	rows := []Row{{mark = {n = 3}}, {mark = {n = 2}}, {mark = {n = 1}}}
	s := tc.Runs{selected = 2}
	testing.expect(t, tc.runs_open(&s, rows))
	testing.expect_value(t, s.open, u64(2))
	index, found := tc.runs_next(s, rows, 0, 3)
	testing.expect(t, found)
	testing.expect_value(t, index, 1)
	rows[1].class, rows[1].stale = .Settled, false
	_, found = tc.runs_next(s, rows, 0, 3)
	testing.expect(t, !found)
	testing.expect(t, !tc.runs_poll(&s, rows, 0, 3, 5000))
}

@(test)
reading_order_and_limit :: proc(t: ^testing.T) {
	rows: [dynamic]Row
	defer delete(rows)
	for i in 0 ..< 1100 {append(&rows, Row{mark = {n = u64(1100 - i), class = .Settled}})}
	rows[1023].class = .Unread
	rows[1024].class = .Unread
	rows[1050].class = .Unread
	s := tc.Runs{selected = 1100}

	index, found := tc.runs_next(s, rows[:], 1049, 1052)
	testing.expect(t, found)
	testing.expect_value(t, index, 1050)
	rows[1050].class = .Settled
	index, found = tc.runs_next(s, rows[:], 1049, 1052)
	testing.expect(t, found)
	testing.expect_value(t, index, 1023)
	rows[1023].class = .Settled
	_, found = tc.runs_next(s, rows[:], 1049, 1052)
	testing.expect(t, !found)
}

// What one stream produced, keys and effects apart. None and Other are left out.
Decoded :: struct {
	effects: [16]input.Effect,
	keys:    [16]input.Nav_Key,
	effect_n, key_n: int,
}

note :: proc(d: ^Decoded, effect: input.Effect, key: input.Nav_Key) {
	if effect != .None {
		d.effects[d.effect_n] = effect
		d.effect_n += 1
	}
	if key != .Other {
		d.keys[d.key_n] = key
		d.key_n += 1
	}
}

// Feeds stream in two parts, with a tick 100 ms later between them.
split_feed :: proc(s: ^input.State, stream: string, cut: int) -> (d: Decoded) {
	for i in 0 ..< cut {
		effect, key := input.nav_step(s, stream[i], 0)
		note(&d, effect, key)
	}
	effect, key := input.nav_tick(s, 100)
	note(&d, effect, key)
	for i in cut ..< len(stream) {
		effect, key = input.nav_step(s, stream[i], 100)
		note(&d, effect, key)
	}
	return
}

@(test)
arrows_and_sequences :: proc(t: ^testing.T) {
	Case :: struct {
		stream: string,
		effect: input.Effect, // None when the stream alone does nothing
	}
	cases := []Case{
		{"\x1b[A", .Up}, {"\x1b[B", .Down}, {"\x1bOA", .Up},
		{"\x1b[C", .None}, {"\x1b[5~", .None}, {"\x1b[2~", .None}, {"\x1b[1;5B", .None},
		{"\x1bj", .None}, {"\x1b[201~", .None},
	}
	for c in cases {
		for cut in 0 ..= len(c.stream) {
			s: input.State
			d := split_feed(&s, c.stream, cut)
			want := 0 if c.effect == .None else 1
			testing.expectf(t, d.effect_n == want && d.key_n == 0, "%q cut %d: %d effects %d keys", c.stream, cut, d.effect_n, d.key_n)
			if want == 1 {testing.expectf(t, d.effects[0] == c.effect, "%q cut %d: %v", c.stream, cut, d.effects[0])}
			testing.expectf(t, s.fault == .None, "%q cut %d faulted", c.stream, cut)
			effect, _ := input.nav_step(&s, 'j', 100)
			testing.expectf(t, effect == .Down, "%q cut %d: j gave %v", c.stream, cut, effect)
		}
	}
}

feed :: proc(s: ^input.State, stream: string, now: i64) {
	for i in 0 ..< len(stream) {input.nav_step(s, stream[i], now)}
}

@(test)
escape_is_a_key_after_a_delay :: proc(t: ^testing.T) {
	{
		s: input.State
		feed(&s, "\x1b", 0)
		effect, key := input.nav_tick(&s, 499)
		testing.expect_value(t, effect, input.Effect.None)
		testing.expect_value(t, key, input.Nav_Key.Other)
		effect, key = input.nav_tick(&s, 500)
		testing.expect_value(t, key, input.Nav_Key.Back)
	}
	{
		s: input.State
		feed(&s, "/ab\x1b", 0)
		effect, key := input.nav_tick(&s, 500)
		testing.expect_value(t, effect, input.Effect.Redraw)
		testing.expect_value(t, key, input.Nav_Key.Other)
		testing.expect_value(t, s.focus, input.Focus.Browse)
		testing.expect_value(t, input.draft(&s), "")
	}
	{
		s: input.State
		feed(&s, "\x1b", 0)
		input.nav_step(&s, '[', 100)
		effect, _ := input.nav_step(&s, 'A', 100)
		testing.expect_value(t, effect, input.Effect.Up)
	}
	prefixes := []string{"\x1b[", "\x1b[2", "\x1b[20", "\x1b[200", "\xe9"}
	for prefix in prefixes {
		for first in ([]i64{499, 5000}) {
			s: input.State
			feed(&s, prefix, 0)
			for now in ([]i64{499, 500, 5000, 6000}) {
				if now < first {continue}
				effect, key := input.nav_tick(&s, now)
				testing.expectf(t, effect != .Fail && key == .Other, "%q at %d: %v %v", prefix, now, effect, key)
			}
			effect, _ := input.nav_step(&s, 'j', 6000)
			testing.expectf(t, effect == .Down, "%q: j gave %v", prefix, effect)
		}
		// A search keeps its draft.
		s: input.State
		feed(&s, "/ab", 0)
		feed(&s, prefix, 0)
		effect, key := input.nav_tick(&s, 500)
		testing.expectf(t, key == .Other && s.focus == .Edit && input.draft(&s) == "ab", "%q changed the search", prefix)
		if prefix == "\xe9" {
			testing.expect_value(t, effect, input.Effect.Redraw)
			testing.expect_value(t, s.notice, input.Notice.Rejected_Text)
		}
	}
	// Only a complete paste marker can still time out.
	s: input.State
	feed(&s, "\x1b[200~", 0)
	effect, _ := input.nav_tick(&s, 5000)
	testing.expect_value(t, effect, input.Effect.Fail)
}

@(test)
paste_stays_inert :: proc(t: ^testing.T) {
	stream := "\x1b[200~\rbq\x1b[201~"
	for cut in 0 ..= len(stream) {
		s: input.State
		d := split_feed(&s, stream, cut)
		testing.expectf(t, d.key_n == 0 && d.effect_n == 1 && d.effects[0] == .Redraw, "cut %d: %d effects %d keys", cut, d.effect_n, d.key_n)
		testing.expectf(t, s.notice == .Paste_Ignored && s.fault == .None, "cut %d: %v %v", cut, s.notice, s.fault)
	}
	s: input.State
	input.step(&s, 0x1b, 0)
	input.step(&s, '[', 0)
	testing.expect_value(t, input.step(&s, 'A', 0), input.Effect.Fail)
}

// --- whole sessions ----------------------------------------------------------

Fake_Run :: struct {
	n:        u64,
	state:    runhome.State,
	workflow: string,
	version:  i64,
	has_view: bool,
}

// One scripted read. An event without data is an idle read.
Event :: struct {
	data:    string,
	advance: i64,
	change:  proc(f: ^Fake),
}

Fake :: struct {
	allocator:     mem.Allocator, // the fake's own memory
	runs:          [dynamic]Fake_Run, // strictly descending
	reads:         [8]int, // by run number
	events:        []Event,
	at:            int,
	clock:         i64,
	width, height: int,
	last:          string, // the frame drawn last, owned
	frames:        [dynamic]string, // the frame seen before each read, owned
	written:       strings.Builder,
	opens, closes: int,
	fail_size, fail_draw, fail_close: bool,
	scan_fails:    bool,
	trip:          ^Trip, // armed after a scan when fail_rows
	fail_rows:     bool,
}

// Refuses one allocation, chosen by size or by being the next one.
Trip :: struct {
	backing: mem.Allocator,
	size:    int,
	armed:   bool,
}

trip_proc :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old_memory: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	trip := (^Trip)(data)
	if mode == .Alloc || mode == .Alloc_Non_Zeroed {
		if trip.armed || (trip.size != 0 && size == trip.size) {
			trip.armed = false
			return nil, .Out_Of_Memory
		}
	}
	return trip.backing.procedure(trip.backing.data, mode, size, alignment, old_memory, old_size, loc)
}

fake_init :: proc(f: ^Fake, events: []Event, height := 6) {
	f.allocator = context.allocator
	f.events = events
	f.width, f.height = 80, height
	f.frames = make([dynamic]string, f.allocator)
	f.written = strings.builder_make(f.allocator)
	f.runs = make([dynamic]Fake_Run, f.allocator)
	append(&f.runs,
	       Fake_Run{3, .Running, "daily", 2, false},
	       Fake_Run{2, .Completed, "daily", 2, true},
	       Fake_Run{1, .Failed, "ask", 1, true})
}

fake_destroy :: proc(f: ^Fake) {
	delete(f.last, f.allocator)
	for frame in f.frames {delete(frame, f.allocator)}
	delete(f.frames)
	delete(f.runs)
	strings.builder_destroy(&f.written)
}

fake_open :: proc(user: rawptr) -> bool {
	(^Fake)(user).opens += 1
	return true
}

fake_write :: proc(user: rawptr, data: []byte) -> (int, bool) {
	strings.write_bytes(&(^Fake)(user).written, data)
	return len(data), false
}

fake_size :: proc(user: rawptr) -> (int, int, bool) {
	f := (^Fake)(user)
	return f.width, f.height, !f.fail_size
}

// The screen as text lines without trailing spaces.
fake_draw :: proc(user: rawptr, screen: ^ui.Screen) -> bool {
	f := (^Fake)(user)
	if f.fail_draw {return false}
	text := strings.builder_make(f.allocator)
	defer strings.builder_destroy(&text)
	for y in 0 ..< screen.height {
		line := strings.builder_make(f.allocator)
		defer strings.builder_destroy(&line)
		for x in 0 ..< screen.width {
			cell := &screen.current[y * screen.width + x]
			if cell.span == 1 {continue}
			strings.write_string(&line, string(cell.bytes[:cell.n]) if cell.n > 0 else " ")
		}
		if y > 0 {strings.write_byte(&text, '\n')}
		strings.write_string(&text, strings.trim_right(strings.to_string(line), " "))
	}
	delete(f.last, f.allocator)
	f.last, _ = strings.clone(strings.to_string(text), f.allocator)
	return true
}

fake_read :: proc(user: rawptr, dst: []byte) -> (int, bool) {
	f := (^Fake)(user)
	if f.at >= len(f.events) {return 0, false}
	frame, _ := strings.clone(f.last, f.allocator)
	append(&f.frames, frame)
	event := f.events[f.at]
	f.at += 1
	if event.change != nil {event.change(f)}
	f.clock += event.advance
	return copy(dst, event.data), true
}

fake_waiting :: proc(user: rawptr) -> bool {
	f := (^Fake)(user)
	return f.at < len(f.events) && len(f.events[f.at].data) > 0
}

fake_now :: proc(user: rawptr) -> i64 {
	return (^Fake)(user).clock
}

fake_close :: proc(user: rawptr) -> bool {
	f := (^Fake)(user)
	f.closes += 1
	return !f.fail_close
}

fake_scan :: proc(user: rawptr, a: mem.Allocator) -> (list: []u64, ok: bool) {
	f := (^Fake)(user)
	if f.scan_fails {return nil, false}
	list = make([]u64, len(f.runs), a)
	for run, i in f.runs {list[i] = run.n}
	if f.fail_rows {
		f.fail_rows = false
		f.trip.armed = true
	}
	return list, true
}

fake_run_read :: proc(user: rawptr, n: u64, info: ^tui.Run_Info, report: ^host.Report) -> bool {
	f := (^Fake)(user)
	for run in f.runs {
		if run.n != n {continue}
		f.reads[n] += 1
		info.state = run.state
		info.workflow_len = copy(info.workflow[:], run.workflow)
		info.version = run.version
		if run.has_view {
			report^ = {}
			report.kind = .View_Report
			view := &report.view
			view.used = 2
			view.has_terminal = true
			view.terminal.cause = .Timeout if run.state == .Failed else .Succeeded
			view.receipt_count = 2
			view.receipts[0] = rs.Receipt{attempt = 1, disposition = .Success, revision = 5, output = {size = 120}}
			view.receipts[1] = rs.Receipt{attempt = 2, disposition = .Success, revision = 9}
		}
		return true
	}
	return false
}

fake_host :: proc(f: ^Fake) -> tui.Host {
	return {user = f, open = fake_open, write = fake_write, size = fake_size, read = fake_read,
	        draw = fake_draw, now = fake_now, close = fake_close, waiting = fake_waiting}
}

fake_source :: proc(f: ^Fake) -> tui.Runs_Source {
	return {user = f, scan = fake_scan, read = fake_run_read}
}

session :: proc(f: ^Fake) -> bool {
	return tui.run_runs(fake_host(f), fake_source(f))
}

PASTE_PAIR :: tui.PASTE_ON + tui.PASTE_OFF

LIST_FOOTER :: "j/k move   Enter open   r refresh   / find   q quit"
RUN_FOOTER :: "j/k move   r refresh   / find   b back   q quit"

LIST_AT_3 :: "Noko   Runs   3\nnewest first\n> 3     Running       daily   version 2\n  2     Completed     daily   version 2\n  1     Failed        ask   version 1\n" + LIST_FOOTER
LIST_AT_2 :: "Noko   Runs   3\nnewest first\n  3     Running       daily   version 2\n> 2     Completed     daily   version 2\n  1     Failed        ask   version 1\n" + LIST_FOOTER
RUN_2 :: "Noko   Run 2   daily   version 2\nCompleted   steps 2   active 0   receipts 2\n> Attempt 1   Success   rev 5   120 bytes\n  Attempt 2   Success   rev 9   0 bytes\n\n" + RUN_FOOTER

@(test)
list_opens_the_painted_run :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f, []Event{{}, {data = "\x1b[B"}, {data = "\r"}, {}, {data = "b"}, {data = "q"}})
	defer fake_destroy(&f)
	testing.expect(t, session(&f))
	testing.expect_value(t, len(f.frames), 6)
	if len(f.frames) != 6 {return}
	testing.expect_value(t, f.frames[0], LIST_AT_3)
	testing.expect_value(t, f.frames[2], LIST_AT_2)
	testing.expect_value(t, f.frames[3], RUN_2)
	testing.expect_value(t, f.frames[5], LIST_AT_2)
	testing.expect_value(t, strings.to_string(f.written), PASTE_PAIR)
	testing.expect_value(t, f.opens, 1)
	testing.expect_value(t, f.closes, 1)
}

add_run_4 :: proc(f: ^Fake) {
	inject_at(&f.runs, 0, Fake_Run{4, .Completed, "daily", 2, true})
}

@(test)
new_run_does_not_move_the_selection :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f, []Event{{}, {data = "jj"}, {advance = 2100, change = add_run_4}, {data = "\r"}, {}, {data = "q"}}, 8)
	defer fake_destroy(&f)
	testing.expect(t, session(&f))
	testing.expect_value(t, len(f.frames), 6)
	if len(f.frames) != 6 {return}
	grown := "Noko   Runs   4\nnewest first\n  4     Completed     daily   version 2\n  3     Running       daily   version 2\n  2     Completed     daily   version 2\n> 1     Failed        ask   version 1\n\n" + LIST_FOOTER
	testing.expect_value(t, f.frames[3], grown)
	testing.expectf(t, strings.has_prefix(f.frames[4], "Noko   Run 1   ask   version 1\nFailed (Timeout)   steps 2   active 0   receipts 2\n"), "%q", f.frames[4])
}

finish_run_3 :: proc(f: ^Fake) {
	for &run in f.runs {
		if run.n == 3 {run.state, run.has_view = .Completed, true}
	}
}

@(test)
running_run_shows_details_when_it_ends :: proc(t: ^testing.T) {
	f: Fake
	fake_init(&f, []Event{{}, {data = "\r"}, {advance = 2100, change = finish_run_3}, {advance = 2100}, {advance = 2100}, {data = "q"}})
	defer fake_destroy(&f)
	testing.expect(t, session(&f))
	testing.expect_value(t, len(f.frames), 6)
	if len(f.frames) != 6 {return}
	running := "Noko   Run 3   daily   version 2\nRunning\nDetails appear when the run pauses or ends.\n\n\n" + RUN_FOOTER
	ended := "Noko   Run 3   daily   version 2\nCompleted   steps 2   active 0   receipts 2\n> Attempt 1   Success   rev 5   120 bytes\n  Attempt 2   Success   rev 9   0 bytes\n\n" + RUN_FOOTER
	testing.expect_value(t, f.frames[2], running)
	testing.expect_value(t, f.frames[3], ended)
	testing.expect_value(t, f.frames[5], ended)
	// Once in the list, once on opening and once when the poll found it ended.
	testing.expect_value(t, f.reads[3], 3)
}

break_scan :: proc(f: ^Fake) {
	f.scan_fails = true
}

@(test)
failures_restore_the_terminal :: proc(t: ^testing.T) {
	Fault :: enum {Size, Draw, Read, Close}
	for fault in Fault {
		f: Fake
		events := []Event{{}, {data = "q"}}
		fake_init(&f, events[:0] if fault == .Read else events)
		defer fake_destroy(&f)
		f.fail_size = fault == .Size
		f.fail_draw = fault == .Draw
		f.fail_close = fault == .Close
		testing.expectf(t, !session(&f), "%v succeeded", fault)
		testing.expectf(t, strings.to_string(f.written) == PASTE_PAIR, "%v: %q", fault, strings.to_string(f.written))
		testing.expectf(t, f.opens == 1 && f.closes == 1, "%v: %d opens %d closes", fault, f.opens, f.closes)
	}
	backing := context.allocator
	{
		// No report: the terminal is never touched.
		f: Fake
		fake_init(&f, []Event{})
		defer fake_destroy(&f)
		trip := Trip{backing = backing, size = size_of(host.Report)}
		context.allocator = {trip_proc, &trip}
		testing.expect(t, !session(&f))
		testing.expect_value(t, f.opens, 0)
		testing.expect_value(t, f.closes, 0)
	}
	{
		// No screen.
		f: Fake
		fake_init(&f, []Event{{}})
		defer fake_destroy(&f)
		trip := Trip{backing = backing, size = 2 * 80 * 6 * size_of(ui.Cell)}
		context.allocator = {trip_proc, &trip}
		testing.expect(t, !session(&f))
		testing.expect_value(t, strings.to_string(f.written), PASTE_PAIR)
		testing.expect_value(t, f.closes, 1)
	}
	{
		// No memory for the rows: the list says so and the next poll repairs it.
		f: Fake
		fake_init(&f, []Event{{}, {advance = 2100}, {}, {data = "q"}})
		defer fake_destroy(&f)
		trip := Trip{backing = backing}
		f.trip, f.fail_rows = &trip, true
		context.allocator = {trip_proc, &trip}
		testing.expect(t, session(&f))
		testing.expect_value(t, len(f.frames), 4)
		if len(f.frames) == 4 {
			testing.expect_value(t, f.frames[0], "Noko   Runs   0\nthe runs folder cannot be read; showing the last list\n\n\n\n" + LIST_FOOTER)
			testing.expect_value(t, f.frames[2], LIST_AT_3)
		}
	}
	// A scan that starts to fail keeps the list and warns.
	f: Fake
	fake_init(&f, []Event{{}, {data = "r", change = break_scan}, {}, {data = "q"}})
	defer fake_destroy(&f)
	testing.expect(t, session(&f))
	testing.expect_value(t, len(f.frames), 4)
	if len(f.frames) != 4 {return}
	kept := "Noko   Runs   3\nthe runs folder cannot be read; showing the last list\n> 3     Running       daily   version 2\n  2     Completed     daily   version 2\n  1     Failed        ask   version 1\n" + LIST_FOOTER
	testing.expect_value(t, f.frames[3], kept)
}
