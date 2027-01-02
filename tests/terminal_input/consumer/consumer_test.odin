package terminal_input_consumer

// Public consumer of odin/terminalinput and of the odin/tui session boundary.
// Every effect goes to a recording sink. No terminal or store is touched.

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import ui "../../../vendor/neko"
import host "../../../odin/runhost"
import rs "../../../odin/runstate"
import input "../../../odin/terminalinput"
import tui "../../../odin/tui"

START :: "\x1b[200~"
END :: "\x1b[201~"

feed :: proc(s: ^input.State, text: string, now: i64 = 0) -> (last: input.Effect) {
	for i in 0 ..< len(text) {
		last = input.step(s, text[i], now)
	}
	return
}

editing :: proc() -> (s: input.State) {
	feed(&s, "/")
	return
}

draft_is :: proc(t: ^testing.T, s: ^input.State, want: string, loc := #caller_location) {
	testing.expect_value(t, input.draft(s), want, loc = loc)
}

@(test)
append_space_matches_the_proof :: proc(t: ^testing.T) {
	testing.expect(t, input.fits(0, 0))
	testing.expect(t, input.fits(256, 0))
	testing.expect(t, input.fits(255, 1))
	testing.expect(t, !input.fits(256, 1))
	testing.expect(t, input.fits(0, 256))
	testing.expect(t, !input.fits(0, 257))
	testing.expect(t, !input.fits(1, max(int)))
	testing.expect(t, input.fits_columns(1, 1))
	testing.expect(t, input.fits_columns(2, 2))
	testing.expect(t, !input.fits_columns(2, 1))
}

@(test)
every_split_gives_the_same_state :: proc(t: ^testing.T) {
	stream := "/e\u0301" + START + "界 q" + END + "\x7f４" + START + "a\x03b" + END + "z"
	whole := input.State{}
	feed(&whole, stream)
	draft_is(t, &whole, "e\u0301界 ４z")
	for at in 0 ..= len(stream) {
		split: input.State
		feed(&split, stream[:at])
		testing.expect_value(t, input.tick(&split, 0), input.Effect.None)
		feed(&split, stream[at:])
		testing.expect(t, split == whole, fmt.tprintf("split at %d", at))
	}
	bytewise: input.State
	for i in 0 ..< len(stream) {
		input.step(&bytewise, stream[i], 0)
		input.tick(&bytewise, 0)
	}
	testing.expect(t, bytewise == whole)
}

@(test)
invalid_text_never_changes_the_draft_or_acts :: proc(t: ^testing.T) {
	bad := [?]string{
		"\xff", "\x80", "\xc0\xaf", "\xed\xa0\x80", "\xe0\x80\x80", "\xf4\x90\x80\x80",
		"\xc2\x85", "\u200b", "\u200d", "\ufeff", "\u0301", "\x01", "\t",
	}
	for text in bad {
		typed := editing()
		feed(&typed, text)
		draft_is(t, &typed, "")
		testing.expect_value(t, typed.notice, input.Notice.Rejected_Text)
		pasted := editing()
		feed(&pasted, START)
		feed(&pasted, text)
		feed(&pasted, END)
		draft_is(t, &pasted, "")
		testing.expect_value(t, pasted.notice, input.Notice.Paste_Rejected)
	}
	// The failed continuation is consumed with its scalar.
	s := editing()
	testing.expect_value(t, feed(&s, "\xe7q"), input.Effect.Redraw)
	draft_is(t, &s, "")
	browse: input.State
	testing.expect_value(t, feed(&browse, "\xe7q"), input.Effect.None)
	testing.expect_value(t, feed(&browse, "q"), input.Effect.Quit)
	// A truncated scalar at paste end rejects the whole payload.
	cut := editing()
	feed(&cut, "a" + START + "b\xe7\x95" + END)
	draft_is(t, &cut, "a")
	// An escape interrupting a scalar still starts a frame.
	broken := editing()
	feed(&broken, "\xe7" + START + "ok" + END)
	draft_is(t, &broken, "ok")
}

@(test)
leading_marks_are_refused_and_attached_marks_are_kept :: proc(t: ^testing.T) {
	// Nonspacing, spacing and enclosing marks, alone and before a base.
	for orphan in ([]string{"\u0301", "\u0903", "\u20dd", "\u0301a"}) {
		pasted := editing()
		before := pasted
		testing.expect_value(t, feed(&pasted, START), input.Effect.None)
		feed(&pasted, orphan)
		testing.expect_value(t, feed(&pasted, END), input.Effect.Redraw)
		testing.expect(t, pasted.text == before.text && pasted.used == 0 && pasted.focus == before.focus)
		testing.expect_value(t, pasted.notice, input.Notice.Paste_Rejected)
	}
	for orphan in ([]string{"\u0301", "\u0903", "\u20dd"}) {
		typed := editing()
		before := typed
		testing.expect_value(t, feed(&typed, orphan), input.Effect.Redraw)
		testing.expect(t, typed.text == before.text && typed.used == 0 && typed.focus == before.focus)
		testing.expect_value(t, typed.notice, input.Notice.Rejected_Text)
		feed(&typed, "q")
		draft_is(t, &typed, "q")
	}
	Joined :: struct {
		base, mark: string,
	}
	for c in ([]Joined{{"e", "\u0301"}, {"\u0915", "\u0903"}, {"界", "\u20dd"}}) {
		text := fmt.tprintf("%s%s", c.base, c.mark)
		typed := editing()
		feed(&typed, text)
		draft_is(t, &typed, text)
		pasted := editing()
		feed(&pasted, c.base)
		feed(&pasted, START)
		feed(&pasted, c.mark)
		feed(&pasted, END)
		draft_is(t, &pasted, text)
		feed(&pasted, "\x7f")
		draft_is(t, &pasted, "")
	}
	stream := "/\u0301" + START + "\u0903a" + END + "e" + START + "\u0301" + END
	whole: input.State
	feed(&whole, stream)
	draft_is(t, &whole, "e\u0301")
	for at in 0 ..= len(stream) {
		split: input.State
		feed(&split, stream[:at])
		feed(&split, stream[at:])
		testing.expect(t, split == whole, fmt.tprintf("split at %d", at))
	}
}

@(test)
clusters_are_bounded_and_deleted_whole :: proc(t: ^testing.T) {
	s := editing()
	feed(&s, "é界e")
	for _ in 0 ..< 15 {feed(&s, "\u0301")}
	testing.expect_value(t, len(input.draft(&s)), len("é界") + 31)
	feed(&s, "\u0301")
	testing.expect_value(t, s.notice, input.Notice.Rejected_Text)
	testing.expect_value(t, len(input.draft(&s)), len("é界") + 31)
	feed(&s, "\x08")
	draft_is(t, &s, "é界")
	feed(&s, "\x7f")
	draft_is(t, &s, "é")
	feed(&s, "\x7f\x7f")
	draft_is(t, &s, "")
	testing.expect_value(t, input.suffix("é界", 3), "é界")
	testing.expect_value(t, input.suffix("e\u0301界", 3), "e\u0301界")
	testing.expect_value(t, input.suffix("e\u0301界", 2), "界")
	testing.expect_value(t, input.suffix("e\u0301界", 1), "")
	testing.expect_value(t, input.suffix("e\u0301界", 0), "")
}

@(test)
paste_is_bounded_and_drains_to_the_end_marker :: proc(t: ^testing.T) {
	long := strings.repeat("z", 4097)
	defer delete(long)
	exact := editing()
	feed(&exact, START)
	feed(&exact, long[:256])
	draft_is(t, &exact, "")
	feed(&exact, END)
	testing.expect_value(t, len(input.draft(&exact)), 256)
	testing.expect_value(t, feed(&exact, "a"), input.Effect.Redraw)
	testing.expect_value(t, exact.notice, input.Notice.Text_Full)

	over := editing()
	feed(&over, START)
	feed(&over, long[:257])
	feed(&over, END + "k")
	draft_is(t, &over, "k")

	body := editing()
	feed(&body, START)
	testing.expect_value(t, feed(&body, long[:4096]), input.Effect.None)
	feed(&body, END)
	testing.expect_value(t, body.notice, input.Notice.Paste_Rejected)

	drain := editing()
	feed(&drain, START)
	testing.expect_value(t, feed(&drain, long), input.Effect.Fail)
	testing.expect_value(t, drain.fault, input.Fault.Overflow)
	testing.expect_value(t, feed(&drain, "q"), input.Effect.Fail)

	for poison in ([]string{"\r", "\n", "\x03", "\x04", "\x07", "\x1b", "\x1b[20", START, "\x7f"}) {
		s := editing()
		feed(&s, "old" + START + "new")
		feed(&s, poison)
		testing.expect_value(t, feed(&s, "more" + END), input.Effect.Redraw)
		draft_is(t, &s, "old")
		testing.expect_value(t, s.notice, input.Notice.Paste_Rejected)
		testing.expect(t, !s.pasting)
	}
	mark := editing()
	feed(&mark, "e" + START + "\u0301" + END)
	draft_is(t, &mark, "e\u0301")
	empty := editing()
	testing.expect_value(t, feed(&empty, START + END), input.Effect.None)
}

@(test)
deadlines_and_protocol_errors_fail_closed :: proc(t: ^testing.T) {
	for opening in ([]string{"\x1b", "\x1b[20", START, START + "abc\x1b[2", "\xe7\x95"}) {
		s := editing()
		feed(&s, opening, 1000)
		testing.expect_value(t, input.tick(&s, 5999), input.Effect.None)
		testing.expect_value(t, input.tick(&s, 6000), input.Effect.Fail)
		testing.expect_value(t, s.fault, input.Fault.Timeout)
	}
	// Continuous input does not extend the deadline.
	busy := editing()
	feed(&busy, START, 0)
	for now in i64(1) ..< 50 {testing.expect_value(t, feed(&busy, "z", now * 100), input.Effect.None)}
	testing.expect_value(t, feed(&busy, "z", 5000), input.Effect.Fail)
	for bad in ([]string{"\x1b[A", "\x1bq", END, "\x1b[200x", "\x1b\x1b"}) {
		s: input.State
		testing.expect_value(t, feed(&s, bad), input.Effect.Fail)
		testing.expect_value(t, s.fault, input.Fault.Protocol)
	}
}

Table :: struct {
	rows: []string,
}

table_row :: proc(user: rawptr, index: int, buf: []u8) -> string {
	row := (^Table)(user).rows[index]
	return string(buf[:copy(buf, row)])
}

@(test)
find_reads_the_current_rows_in_order :: proc(t: ^testing.T) {
	a := [?]string{"Attempt 9   Failure   rev 11   3 bytes", "Attempt 4   Success   rev 7   0 bytes", "Attempt 4   Success   rev 8   0 bytes"}
	b := [?]string{a[2], a[0]}
	cases := [?]struct {
		rows:  []string,
		query: string,
		index: int,
		found: bool,
	}{
		{a[:], "Attempt ４", 1, true},
		{a[:], "rev ８", 2, true},
		{a[:], "Failure", 0, true},
		{b[:], "Attempt 4", 0, true},
		{b[:], "Attempt ９", 1, true},
		{a[:], "failure", 0, false},
		{a[:1], "Attempt 4", 0, false},
		{nil, "Attempt", 0, false},
	}
	for c in cases {
		s := editing()
		feed(&s, c.query)
		testing.expect_value(t, feed(&s, "\r"), input.Effect.Find)
		table := Table{c.rows}
		index, found := input.resolve(&s, len(c.rows), {&table, table_row})
		testing.expect_value(t, found, c.found)
		testing.expect_value(t, index, c.index)
		draft_is(t, &s, "" if c.found else c.query)
		testing.expect_value(t, s.focus, input.Focus.Browse if c.found else input.Focus.Edit)
		if !c.found {testing.expect_value(t, s.notice, input.Notice.No_Receipts if c.rows == nil else input.Notice.No_Match)}
	}
	empty := editing()
	testing.expect_value(t, feed(&empty, "\n"), input.Effect.Redraw)
	testing.expect_value(t, empty.notice, input.Notice.Empty_Find)
}

// --- the session boundary with a recording sink ------------------------------

Event :: struct {
	data:          string,
	width, height: int, // zero keeps the current size
	starve:        bool, // refuse every allocation from this read on
}

Sink :: struct {
	events:                              []Event,
	at, width, height:                   int,
	short:                               bool, // one byte per write after an interrupt
	interrupted:                         bool,
	fail_write:                          int, // one based write call, zero never
	fail_open, fail_size, fail_close:    bool,
	fail_draw, fail_refresh:             bool,
	writes, closes, draws, refreshes:    int,
	wrote:                               [64]u8,
	wrote_n:                             int,
	footer:                              [256]u8,
	footer_n:                            int,
	selected:                            int,
	starved:                             bool,
}

sink_open :: proc(user: rawptr) -> bool {return !(^Sink)(user).fail_open}

sink_close :: proc(user: rawptr) -> bool {
	s := (^Sink)(user)
	s.closes += 1
	return !s.fail_close
}

sink_write :: proc(user: rawptr, data: []byte) -> (int, bool) {
	s := (^Sink)(user)
	if s.short && !s.interrupted {
		s.interrupted = true
		return -1, true
	}
	s.interrupted = false
	s.writes += 1
	if s.writes == s.fail_write {return 0, false}
	n := 1 if s.short else len(data)
	s.wrote_n += copy(s.wrote[s.wrote_n:], data[:n])
	return n, false
}

sink_size :: proc(user: rawptr) -> (width, height: int, ok: bool) {
	s := (^Sink)(user)
	return s.width, s.height, !s.fail_size
}

sink_read :: proc(user: rawptr, dst: []byte) -> (int, bool) {
	s := (^Sink)(user)
	if s.at == len(s.events) {return 0, false}
	event := s.events[s.at]
	s.at += 1
	if event.width != 0 {s.width, s.height = event.width, event.height}
	if event.starve {s.starved = true}
	return copy(dst, event.data), true
}

// Refuses new allocations once armed. Frees still reach the backing allocator.
Gate :: struct {
	backing: mem.Allocator,
	armed:   ^bool,
}

gate_proc :: proc(
	data: rawptr, mode: mem.Allocator_Mode, size, alignment: int,
	old_memory: rawptr, old_size: int, location := #caller_location,
) -> ([]byte, mem.Allocator_Error) {
	gate := (^Gate)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		if gate.armed^ {return nil, .Out_Of_Memory}
	}
	return gate.backing.procedure(gate.backing.data, mode, size, alignment, old_memory, old_size, location)
}

discard :: proc(user: rawptr, text: string) -> bool {return true}

sink_draw :: proc(user: rawptr, screen: ^ui.Screen) -> bool {
	s := (^Sink)(user)
	if s.fail_draw {return false}
	s.draws += 1
	s.footer_n = 0
	for x in 0 ..< screen.width {
		cell := &screen.current[(screen.height - 1) * screen.width + x]
		if cell.span == 1 {continue}
		if cell.n == 0 {
			s.footer[s.footer_n] = ' '
			s.footer_n += 1
		} else {
			s.footer_n += copy(s.footer[s.footer_n:], cell.bytes[:cell.n])
		}
	}
	return ui.present(screen, {nil, discard}, true)
}

sink_refresh :: proc(user: rawptr, report: ^host.Report) -> bool {
	s := (^Sink)(user)
	s.refreshes += 1
	return !s.fail_refresh
}

sink_now :: proc(user: rawptr) -> i64 {return 0}

sink_observe :: proc(user: rawptr, state: ^input.State, list: ui.List) {
	(^Sink)(user).selected = list.selected
}

session :: proc(sink: ^Sink, count: int) -> bool {
	report := new(host.Report)
	defer free(report)
	report.view.identity.run_id = 1
	report.view.receipt_count = count
	for i in 0 ..< count {
		report.view.receipts[i] = rs.Receipt{attempt = u64(count - i), disposition = .Success, revision = u64(10 + i)}
	}
	if sink.width == 0 {sink.width, sink.height = 80, 12}
	return tui.run_session(tui.Host{
		user = sink, open = sink_open, write = sink_write, size = sink_size, read = sink_read,
		draw = sink_draw, refresh = sink_refresh, now = sink_now, close = sink_close, observe = sink_observe,
	}, report)
}

footer :: proc(s: ^Sink) -> string {return string(s.footer[:s.footer_n])}

@(test)
footer_clips_whole_clusters_and_survives_resize :: proc(t: ^testing.T) {
	cases := [?]struct {
		width: int,
		want:  string,
	}{{80, "Find> e\u0301界"}, {9, "Find> e\u0301界"}, {8, "Find> 界"}, {7, "Find> "}, {4, "Find"}}
	for c in cases {
		events := [?]Event{{data = "/e\u0301\xe7"}, {width = c.width, height = 4}, {data = "\x95\x8c"}}
		sink := Sink{events = events[:]}
		session(&sink, 3)
		testing.expect_value(t, strings.trim_right(footer(&sink), " "), strings.trim_right(c.want, " "))
	}
	// A hidden footer does not consume the draft.
	hidden := [?]Event{{data = "/ab\x1b[2"}, {width = 8, height = 1}, {data = "00~cd\x1b[2"}, {width = 80, height = 12}, {data = "01~"}}
	sink := Sink{events = hidden[:]}
	session(&sink, 3)
	testing.expect_value(t, strings.trim_right(footer(&sink), " "), "Find> abcd")
}

@(test)
find_moves_the_selection_through_the_session :: proc(t: ^testing.T) {
	for count in ([]int{1, 4, 7}) {
		// Attempts run downward, so attempt 1 is the last row.
		events := [?]Event{{data = "/Attempt １\r"}, {data = "q"}}
		sink := Sink{events = events[:]}
		testing.expect(t, session(&sink, count))
		testing.expect_value(t, sink.selected, count - 1)
	}
	batched := [?]Event{{data = "rrr/x"}, {data = "\x07rq"}}
	sink := Sink{events = batched[:]}
	testing.expect(t, session(&sink, 2))
	testing.expect_value(t, sink.refreshes, 1)
}

@(test)
a_failed_resize_allocation_still_restores_the_terminal :: proc(t: ^testing.T) {
	events := [?]Event{{width = 40, height = 6, starve = true}, {data = "q"}}
	sink := Sink{events = events[:]}
	gate := Gate{context.allocator, &sink.starved}
	context.allocator = {gate_proc, &gate}
	ok := session(&sink, 2)
	context.allocator = gate.backing
	testing.expect(t, sink.starved)
	testing.expect(t, !ok)
	// Only the first frame was drawn and the quit was never read.
	testing.expect_value(t, sink.draws, 1)
	testing.expect_value(t, sink.at, 1)
	testing.expect_value(t, string(sink.wrote[:sink.wrote_n]), tui.PASTE_ON + tui.PASTE_OFF)
	testing.expect_value(t, sink.closes, 1)
}

@(test)
every_failure_still_disables_paste_and_closes :: proc(t: ^testing.T) {
	both := tui.PASTE_ON + tui.PASTE_OFF
	quit := [?]Event{{data = "q"}}
	refresh := [?]Event{{data = "r"}}
	huge := [?]Event{{width = 5000, height = 10}}

	ok := Sink{events = quit[:]}
	testing.expect(t, session(&ok, 2))
	testing.expect_value(t, string(ok.wrote[:ok.wrote_n]), both)
	testing.expect_value(t, ok.closes, 1)

	short := Sink{events = quit[:], short = true}
	testing.expect(t, session(&short, 2))
	testing.expect_value(t, string(short.wrote[:short.wrote_n]), both)

	// The enable stops after three bytes. The disable is still sent whole.
	partial := Sink{events = quit[:], short = true, fail_write = 4}
	testing.expect(t, !session(&partial, 2))
	testing.expect_value(t, string(partial.wrote[:partial.wrote_n]), "\x1b[?" + tui.PASTE_OFF)
	testing.expect_value(t, partial.closes, 1)
	testing.expect_value(t, partial.draws, 0)

	disable := Sink{events = quit[:], fail_write = 2}
	testing.expect(t, !session(&disable, 2))
	testing.expect_value(t, disable.closes, 1)

	failures := [?]Sink{
		{events = quit[:], fail_close = true},
		{events = quit[:], fail_size = true},
		{events = quit[:], fail_draw = true},
		{events = refresh[:], fail_refresh = true},
		{events = huge[:]},
		{}, // the read fails at once
	}
	for &sink in failures {
		testing.expect(t, !session(&sink, 2))
		testing.expect_value(t, string(sink.wrote[:sink.wrote_n]), both)
		testing.expect_value(t, sink.closes, 1)
	}

	closed := Sink{fail_open = true}
	testing.expect(t, !session(&closed, 2))
	testing.expect_value(t, closed.writes, 0)
	testing.expect_value(t, closed.closes, 0)

	for _ in 0 ..< 32 {
		again := Sink{events = quit[:]}
		testing.expect(t, session(&again, 3))
	}
}
