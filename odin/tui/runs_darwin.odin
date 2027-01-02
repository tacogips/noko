#+build darwin
package tui

// The run list of `noko tui` and one opened run. There is no thread: rows are
// read between keys, a few at a time. Which row is selected and read next is
// decided in odin/tuicontrol. Contract: docs/migration/noko-tui-list.md

import "core:fmt"
import "core:mem"
import "core:time"
import ui "../../vendor/neko"
import tty "../../vendor/neko/tty"
import host "../runhost"
import runhome "../runhome"
import input "../terminalinput"
import tc "../tuicontrol"

// What one read learned about a run.
Run_Info :: struct {
	state:        runhome.State,
	workflow:     [128]u8, // ASCII, checked by the reader
	workflow_len: int, // zero when unknown
	version:      i64, // zero when unknown
}

// The runs behind the list. user is borrowed for the whole session.
Runs_Source :: struct {
	// lifetime: owned by the caller and outlives run_runs or runs_main.
	user: rawptr,
	// Every run number, strictly descending. The caller deletes list with a.
	scan: proc(user: rawptr, a: mem.Allocator) -> (list: []u64, ok: bool),
	// One run. False when its folder is gone. report.kind is .View_Report only
	// when report holds the details of this very read.
	read: proc(user: rawptr, n: u64, info: ^Run_Info, report: ^host.Report) -> bool,
}

// Rows of the plain list.
@(private)
PLAIN_RUNS :: 64
// The reading slice after which waiting for more rows stops.
@(private)
SLICE_MS :: i64(50)

@(private)
Run_Row :: struct {
	using mark: tc.Run_Mark,
	info:       Run_Info,
	gone:       bool,
}

@(private)
Browser :: struct {
	source:      Runs_Source,
	core:        tc.Runs,
	rows:        []Run_Row, // owned, allocator below
	allocator:   mem.Allocator,
	// lifetime: owned by run_runs, which frees it after the loop.
	report:      ^host.Report,
	detailed:    bool, // report belongs to the open run and holds a view
	unscanned:   bool, // the last scan failed
	keys:        input.State,
	list:        ui.List,
	receipts:    ui.List,
	first, end:  int, // rows painted last
}

// What one key or effect asks of the loop.
@(private)
Turn :: enum u8 {Same, Redraw, Quit, Fail}

// Replace the rows with a new scan. On any failure the old rows stay.
@(private)
rescan :: proc(b: ^Browser) {
	list, ok := b.source.scan(b.source.user, b.allocator)
	defer delete(list, b.allocator)
	if !ok {
		b.unscanned = true
		return
	}
	fresh, err := make([]Run_Row, len(list), b.allocator)
	if err != nil {
		b.unscanned = true
		return
	}
	for n, i in list {fresh[i].n = n}
	tc.runs_adopt(&b.core, b.rows, fresh)
	delete(b.rows, b.allocator)
	b.rows = fresh
	b.unscanned = false
}

// One read into row. A vanished run keeps what was read before. True when
// report holds the details of this read.
@(private)
read_row :: proc(source: Runs_Source, report: ^host.Report, row: ^Run_Row) -> (detailed: bool) {
	info: Run_Info
	report.kind = .None
	present := source.read(source.user, row.n, &info, report)
	row.stale = false
	row.gone = !present
	if !present {
		row.class = .Settled
		return false
	}
	row.info = info
	row.class = .Settled
	#partial switch info.state {
	case .Running, .Not_Recorded, .Unreadable:
		row.class = .Moving
	}
	return report.kind == .View_Report
}

// Scan when due, then read wanted rows until input waits or the slice ends.
@(private)
work :: proc(h: Host, b: ^Browser) -> (redraw: bool) {
	started := h.now(h.user)
	if tc.runs_poll(&b.core, b.rows, b.first, b.end, u64(started)) {
		rescan(b)
		redraw = true
	}
	for {
		index, found := tc.runs_next(b.core, b.rows, b.first, b.end)
		if !found {break}
		row := &b.rows[index]
		detailed := read_row(b.source, b.report, row)
		if b.core.open == row.n {b.detailed = detailed}
		redraw = true
		if h.waiting(h.user) || h.now(h.user) - started >= SLICE_MS {break}
	}
	return
}

@(private)
found_row :: proc(user: rawptr, index: int, buf: []u8) -> string {
	return run_row_text(buf, &(^Browser)(user).rows[index])
}

@(private)
find :: proc(b: ^Browser) {
	if b.core.open == 0 {
		index, found := input.resolve(&b.keys, len(b.rows), {b, found_row})
		if found {tc.runs_pick(&b.core, b.rows, index)}
		return
	}
	count := b.report.view.receipt_count if b.detailed else 0
	index, found := input.resolve(&b.keys, count, {&b.report.view, row_of})
	if found {b.receipts.selected = index}
}

@(private)
move :: proc(b: ^Browser, by: int) {
	if b.core.open == 0 {
		tc.runs_pick(&b.core, b.rows, tc.runs_index(b.core, b.rows) + by)
		return
	}
	b.receipts.selected = max(0, b.receipts.selected + by)
}

@(private)
handle :: proc(b: ^Browser, effect: input.Effect, key: input.Nav_Key) -> Turn {
	turn := Turn.Same
	switch effect {
	case .None:
	case .Quit:
		return .Quit
	case .Fail:
		return .Fail
	case .Down:
		move(b, 1)
		turn = .Redraw
	case .Up:
		move(b, -1)
		turn = .Redraw
	case .Refresh:
		tc.runs_refresh(&b.core, b.rows)
		turn = .Redraw
	case .Find:
		find(b)
		turn = .Redraw
	case .Redraw:
		turn = .Redraw
	}
	switch key {
	case .Other:
		return turn
	case .Open:
		if tc.runs_open(&b.core, b.rows) {
			b.detailed = false
			b.receipts = {}
		}
	case .Back:
		if b.core.open != 0 {
			tc.runs_back(&b.core)
			b.detailed = false
		}
	}
	return .Redraw
}

@(private)
browse :: proc(h: Host, b: ^Browser) -> bool {
	s: ui.Screen
	defer ui.destroy(&s)
	keys: [64]byte
	redraw := true
	// The first scan comes before the first paint: an empty list means no runs.
	work(h, b)
	for {
		width, height, ok := h.size(h.user)
		if !ok {return false}
		if redraw || width != s.width || height != s.height {
			if !ui.resize(&s, width, height) {return false}
			paint_browser(&s, b)
			if !h.draw(h.user, &s) {return false}
			redraw = false
		}
		_, pending := tc.runs_next(b.core, b.rows, b.first, b.end)
		due := u64(h.now(h.user)) >= b.core.poll_at
		n := 0
		if h.waiting(h.user) || (!pending && !due) {
			read_ok: bool
			n, read_ok = h.read(h.user, keys[:])
			if !read_ok || n < 0 || n > len(keys) {return false}
		}
		now := h.now(h.user)
		for i in -1 ..< n {
			effect: input.Effect
			key: input.Nav_Key
			// The clock is applied once before the bytes of this read.
			if i < 0 {
				effect, key = input.nav_tick(&b.keys, now)
			} else {
				effect, key = input.nav_step(&b.keys, keys[i], now)
			}
			switch handle(b, effect, key) {
			case .Same:
			case .Redraw:
				redraw = true
			case .Quit:
				return true
			case .Fail:
				return false
			}
		}
		if work(h, b) {redraw = true}
	}
}

// One interactive session. h.waiting is required. h.refresh and h.observe are
// unused. The paste mode and the terminal are restored on every path after open.
run_runs :: proc(h: Host, source: Runs_Source) -> bool {
	report, err := new(host.Report)
	if err != nil {return false}
	defer free(report)
	b := Browser{source = source, allocator = context.allocator, report = report}
	defer delete(b.rows, b.allocator)
	if !h.open(h.user) {return false}
	ok := send(h, PASTE_ON)
	if ok {ok = browse(h, &b)}
	disabled := send(h, PASTE_OFF)
	closed := h.close(h.user)
	return ok && disabled && closed
}

@(private)
live_waiting :: proc(user: rawptr) -> bool {
	return input_waiting()
}

// The newest runs as plain lines, for redirected input or output.
@(private)
runs_plain :: proc(source: Runs_Source) -> bool {
	report, err := new(host.Report)
	if err != nil {return false}
	defer free(report)
	list, ok := source.scan(source.user, context.allocator)
	defer delete(list)
	if !ok {return false}
	shown := min(len(list), PLAIN_RUNS)
	rows, rows_err := make([]Run_Row, shown)
	if rows_err != nil {return false}
	defer delete(rows)
	for i in 0 ..< shown {
		rows[i].n = list[i]
		read_row(source, report, &rows[i])
	}
	s: ui.Screen
	defer ui.destroy(&s)
	more := 1 if len(list) > shown else 0
	if !ui.resize(&s, 80, 2 + max(1, shown) + more) {return false}
	paint_plain(&s, rows, len(list))
	t: tty.Session
	return tty.draw(&t, &s, false)
}

// `noko tui` without operands. Returns the exit status.
runs_main :: proc(source: Runs_Source) -> int {
	if !tty.available() {
		if runs_plain(source) {return 0}
		fmt.eprintln("noko tui: cannot list the runs")
		return 1
	}
	live: Live
	live.start = time.tick_now()
	// lifetime: live outlives the session, which run_runs ends before returning.
	ok := run_runs(Host{
		user = &live,
		open = live_open,
		write = live_write,
		size = live_size,
		read = live_read,
		draw = live_draw,
		now = live_now,
		close = live_close,
		waiting = live_waiting,
	}, source)
	if !ok {
		fmt.eprintln("noko tui: terminal failed")
		return 1
	}
	return 0
}
