#+build darwin
package tui

// Painting of the run list, one opened run and the plain list. Every write into
// a row buffer is bounded and drops what does not fit.

import "core:fmt"
import ui "../../vendor/neko"
import runhome "../runhome"
import input "../terminalinput"
import tc "../tuicontrol"

@(private)
LIST_HINTS :: "j/k move   Enter open   r refresh   / find   q quit"
@(private)
RUN_HINTS :: "j/k move   r refresh   / find   b back   q quit"
@(private)
NO_RUNS :: "No runs yet. Start one with: noko run WORKFLOW"
@(private)
QUESTION :: "Question: "

// Widths of the number and state columns.
@(private)
NUMBER_COLUMN :: 6
@(private)
STATE_COLUMN :: 14

@(private)
put :: proc(buf: []u8, used: ^int, text: string) {
	used^ += copy(buf[used^:], text)
}

// The text, then spaces up to width, at least two.
@(private)
column :: proc(buf: []u8, used: ^int, text: string, width: int) {
	put(buf, used, text)
	for _ in 0 ..< max(2, width - len(text)) {put(buf, used, " ")}
}

@(private)
workflow_of :: proc(info: ^Run_Info) -> string {
	return string(info.workflow[:clamp(info.workflow_len, 0, len(info.workflow))])
}

@(private)
put_version :: proc(buf: []u8, used: ^int, version: i64) {
	if version <= 0 {return}
	digits: [runhome.MAX_NAME]u8
	put(buf, used, "   version ")
	put(buf, used, runhome.number_text(u64(version), &digits))
}

@(private)
state_word :: proc(row: ^Run_Row) -> string {
	if row.gone {return "Removed"}
	if row.class == .Unread {return "reading"}
	return runhome.state_title(row.info.state)
}

// The one text of a list row. Painting, finding and the plain list read it. The
// result borrows buf.
@(private)
run_row_text :: proc(buf: []u8, row: ^Run_Row) -> string {
	used := 0
	digits: [runhome.MAX_NAME]u8
	column(buf, &used, runhome.number_text(row.n, &digits), NUMBER_COLUMN)
	column(buf, &used, state_word(row), STATE_COLUMN)
	name := workflow_of(&row.info)
	put(buf, &used, name if name != "" else "-")
	put_version(buf, &used, row.info.version)
	return string(buf[:used])
}

@(private)
list_title :: proc(s: ^ui.Screen, area: ui.Rect, count: int) {
	buf: [64]byte
	ui.line(s, area, fmt.bprintf(buf[:], "Noko   Runs   %d", count), .Title)
}

@(private)
reading_newest :: proc(rows: []Run_Row) -> bool {
	for i in 0 ..< min(len(rows), tc.RUNS_AHEAD) {
		if rows[i].class == .Unread {return true}
	}
	return false
}

@(private)
reading_any :: proc(rows: []Run_Row) -> bool {
	for &row in rows {
		if row.class == .Unread {return true}
	}
	return false
}

@(private)
paint_list :: proc(s: ^ui.Screen, b: ^Browser) {
	title, rest := ui.split(ui.begin(s), .Vertical, 1)
	list_title(s, title, len(b.rows))
	second, below := ui.split(rest, .Vertical, 1)
	switch {
	case b.unscanned:
		ui.line(s, second, "the runs folder cannot be read; showing the last list", .Warning)
	case reading_newest(b.rows):
		ui.line(s, second, "reading runs", .Muted)
	case:
		ui.line(s, second, "newest first", .Muted)
	}
	area, footer := ui.split(below, .Vertical, max(0, below.h - 1))
	b.list.selected = max(0, tc.runs_index(b.core, b.rows))
	b.first, b.end = ui.visible(&b.list, len(b.rows), area.h)
	buf: [input.ROW_BYTES]u8
	for i in b.first ..< b.end {
		ui.list_row(s, area, b.list, i, run_row_text(buf[:], &b.rows[i]))
	}
	// Without a successful scan it is unknown whether there are runs.
	if len(b.rows) == 0 && !b.unscanned {ui.line(s, area, NO_RUNS, .Muted)}
	note := ""
	#partial switch b.keys.notice {
	case .No_Receipts:
		note = "no runs"
	case .No_Match:
		if reading_any(b.rows) {note = "no match in the runs read so far"}
	}
	paint_footer(s, footer, &b.keys, LIST_HINTS, note)
}

// The third line of a run screen. Empty when there is nothing to say. The
// result borrows buf. A pending question is painted apart.
@(private)
hint_text :: proc(buf: []u8, row: ^Run_Row, detailed: bool) -> string {
	if row.gone {return "This run is no longer in the runs folder."}
	if row.stale && !detailed {return "Reading"}
	#partial switch row.info.state {
	case .Running:
		return "Details appear when the run pauses or ends."
	case .Not_Recorded:
		return "Reserved but not recorded. It is starting, or noko stopped before any step."
	case .Unreadable:
		return fmt.bprintf(buf, "This run cannot be read. More: noko session show %d", row.n)
	case .Nonterminal:
		return fmt.bprintf(buf, "Stopped before the end. Continue it with: noko session resume %d", row.n)
	}
	return ""
}

@(private)
paint_run :: proc(s: ^ui.Screen, b: ^Browser, row: ^Run_Row) {
	// Room for the title, which holds a workflow ID of up to 128 bytes.
	head: [256]u8
	used := 0
	digits: [runhome.MAX_NAME]u8
	put(head[:], &used, "Noko   Run ")
	put(head[:], &used, runhome.number_text(row.n, &digits))
	if name := workflow_of(&row.info); name != "" {
		put(head[:], &used, "   ")
		put(head[:], &used, name)
	}
	put_version(head[:], &used, row.info.version)
	title, rest := ui.split(ui.begin(s), .Vertical, 1)
	ui.line(s, title, string(head[:used]), .Title)

	v := &b.report.view
	second, below := ui.split(rest, .Vertical, 1)
	stats: [STATS_BYTES + 16]u8
	cause_buf: [CAUSE_BYTES + 4]u8
	cause := ""
	if b.detailed && row.info.state == .Failed {cause = fmt.bprintf(cause_buf[:], " (%v)", v.terminal.cause)}
	counts_buf: [STATS_BYTES]u8
	counts := ""
	if b.detailed {
		counts = fmt.bprintf(counts_buf[:], "   steps %d   active %d   receipts %d", v.used, v.active_count, v.receipt_count)
	}
	ui.line(s, second, fmt.bprintf(stats[:], "%s%s%s", state_word(row), cause, counts), .Accent)

	question := b.detailed && !row.gone && v.has_pending && v.pending_prompt_len > 0
	hint_buf: [128]u8
	hint := "" if question else hint_text(hint_buf[:], row, b.detailed)
	if question {
		line, after := ui.split(below, .Vertical, 1)
		drawn := ui.line(s, line, QUESTION)
		_, tail := ui.split(line, .Horizontal, drawn)
		ui.line(s, tail, string(v.pending_prompt[:clamp(v.pending_prompt_len, 0, len(v.pending_prompt))]))
		below = after
	} else if hint != "" {
		line, after := ui.split(below, .Vertical, 1)
		ui.line(s, line, hint)
		below = after
	}

	area, footer := ui.split(below, .Vertical, max(0, below.h - 1))
	if b.detailed {
		first, end := ui.visible(&b.receipts, v.receipt_count, area.h)
		buf: [input.ROW_BYTES]u8
		for i in first ..< end {
			ui.list_row(s, area, b.receipts, i, receipt_text(buf[:], v, i))
		}
		if v.receipt_count == 0 {ui.line(s, area, "No receipts", .Muted)}
	}
	paint_footer(s, footer, &b.keys, RUN_HINTS)
}

@(private)
paint_browser :: proc(s: ^ui.Screen, b: ^Browser) {
	if b.core.open == 0 {
		paint_list(s, b)
		return
	}
	// The open row always exists: rows are not replaced while a run is open.
	paint_run(s, b, &b.rows[tc.runs_index(b.core, b.rows)])
}

// rows are the newest of total runs. No row carries a selection mark.
@(private)
paint_plain :: proc(s: ^ui.Screen, rows: []Run_Row, total: int) {
	title, rest := ui.split(ui.begin(s), .Vertical, 1)
	list_title(s, title, total)
	second, below := ui.split(rest, .Vertical, 1)
	ui.line(s, second, "newest first", .Muted)
	if len(rows) == 0 {
		ui.line(s, below, NO_RUNS, .Muted)
		return
	}
	buf: [input.ROW_BYTES]u8
	for &row, i in rows {
		place, _ := ui.split(below, .Vertical, 1)
		place.y += i
		_, body := ui.split(place, .Horizontal, 2)
		ui.line(s, body, run_row_text(buf[:], &row))
	}
	if total > len(rows) {
		more: [96]u8
		place, _ := ui.split(below, .Vertical, 1)
		place.y += len(rows)
		ui.line(s, place, fmt.bprintf(more[:], "and %d more: noko session list --after %d", total - len(rows), rows[len(rows) - 1].n))
	}
}
