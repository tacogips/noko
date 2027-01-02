package tui

import "core:fmt"
import ui "../../vendor/neko"
import tty "../../vendor/neko/tty"
import helpout "../helpout"
import host "../runhost"
import input "../terminalinput"

INSPECT_HELP :: `noko tui --inspect [--profile-dir ROOT] [--board DIR --topic topic:SLUG [--topics DIR --bot B]]
                   [--quota-fd 3 --route ROUTE --source SOURCE]
noko tui --inspect --help
  Inspect local stores in a terminal. Up/Down or j/k move, Enter opens, b or Esc goes back.
  / filters, r refreshes, q or Ctrl-C quits. Supply an inherited read pipe for quota.`

HELP :: "noko tui\n  Lists your runs. Up/Down or j/k move   Enter open   b back   r refresh   / find   q quit\nnoko tui --topics [SEND]   noko tui --topic SLUG [SEND]\n  Enter open   m write   Tab next line   c cancel a turn   b back   SEND: options of noko send\nnoko tui --needs-you [GRANT]\n  Enter open   a yes   x no   b back   GRANT: grant of noko workflow continue\nnoko tui --store ROOT --run-id ID\n  j/k move   r refresh   q quit   / find   Redirect output for a plain snapshot.\n  While finding: Enter select   Backspace erase   Ctrl-G cancel."

PROMPT :: "Find> "

// Footer hints of the one-run status view.
@(private)
BROWSE_HINTS :: "j/k move   r refresh   q quit   / find"

// Decimal digits of the widest printed number.
@(private)
NUMBER_BYTES :: 20
// At least the longest spelling of a terminal cause.
@(private)
CAUSE_BYTES :: 32
@(private)
STATS_BYTES :: CAUSE_BYTES + len("   steps    active    receipts ") + 3 * NUMBER_BYTES

@(private)
stats_text :: proc(buf: []u8, v: ^host.View) -> string {
	cause_buf: [CAUSE_BYTES]u8
	cause := "Running"
	if v.has_terminal {cause = fmt.bprintf(cause_buf[:], "%v", v.terminal.cause)}
	return fmt.bprintf(buf, "%s   steps %d   active %d   receipts %d", cause, v.used, v.active_count, v.receipt_count)
}

// The one row formatter. Painting and finding read the same text.
receipt_text :: proc(buf: []byte, v: ^host.View, index: int) -> string {
	r := &v.receipts[index]
	return fmt.bprintf(buf, "Attempt %d   %v   rev %d   %d bytes",
	                   r.attempt, r.disposition, r.revision, r.output.size)
}

notice_text :: proc(notice: input.Notice) -> string {
	switch notice {
	case .None:           return ""
	case .Rejected_Text:  return "text refused"
	case .Text_Full:      return "text full"
	case .Paste_Ignored:  return "paste ignored"
	case .Paste_Rejected: return "paste refused"
	case .Empty_Find:     return "nothing to find"
	case .No_Receipts:    return "no receipts"
	case .No_Match:       return "no match"
	case .Eof_Refused:    return "Ctrl-G cancels"
	}
	return ""
}

// A nil state paints the plain snapshot, which has no footer.
paint :: proc(s: ^ui.Screen, list: ^ui.List, v: ^host.View, state: ^input.State = nil) {
	buf: [input.ROW_BYTES]byte
	title, rest := ui.split(ui.begin(s), .Vertical, 1)
	status := fmt.bprintf(buf[:], "Noko   Run %d   revision %d", v.identity.run_id, v.revision)
	ui.line(s, title, status, .Title)
	stats, below := ui.split(rest, .Vertical, 1)
	stats_buf: [STATS_BYTES]u8
	ui.line(s, stats, stats_text(stats_buf[:], v), .Accent)
	rows, footer := ui.split(below, .Vertical, max(0, below.h-1) if state != nil else below.h)
	a, b := ui.visible(list, v.receipt_count, rows.h)
	for i in a..<b {
		ui.list_row(s, rows, list^, i, receipt_text(buf[:], v, i))
	}
	if v.receipt_count == 0 {ui.line(s, rows, "No receipts", .Muted)}
	if state != nil {paint_footer(s, footer, state)}
}

// The prompt is clipped first. The draft keeps its newest whole clusters.
@(private)
paint_footer :: proc(s: ^ui.Screen, footer: ui.Rect, state: ^input.State, hints := BROWSE_HINTS, replaced := "") {
	note := replaced if replaced != "" else notice_text(state.notice)
	if state.focus == .Browse {
		ui.line(s, footer, note if note != "" else hints, .Muted)
		return
	}
	prompt, field := ui.split(footer, .Horizontal, len(PROMPT))
	ui.line(s, prompt, PROMPT, .Accent)
	drawn := ui.line(s, field, input.suffix(input.draft(state), field.w))
	if note != "" {
		_, tail := ui.split(field, .Horizontal, drawn)
		_, place := ui.split(tail, .Horizontal, 2)
		if len(note) <= place.w {ui.line(s, place, note, .Warning)}
	}
}

process_main :: proc(tail: []string) -> int {
	if len(tail) == 1 && tail[0] == "--help" {
		return helpout.write_help(HELP + "\n")
	}
	// The explicit control form and its private worker never reach the snapshot.
	if len(tail) > 0 && tail[0] == WORKER_ARG {return worker_main(tail[1:])}
	for arg in tail {
		if arg == "--control" {return control_main(tail)}
	}
	report: host.Report
	rc := host.status_snapshot(tail, &report)
	if rc != 0 {
		fmt.eprintln(HELP if rc == 2 else "noko tui: cannot read workflow status")
		return rc
	}
	if !tty.available() {
		s: ui.Screen
		defer ui.destroy(&s)
		t: tty.Session
		if !ui.resize(&s, 80, 2+max(1, report.view.receipt_count)) {return 1}
		list: ui.List
		paint(&s, &list, &report.view)
		if !tty.draw(&t, &s, false) {return 1}
		return 0
	}
	if !run_live(tail, &report) {
		fmt.eprintln("noko tui: terminal or status refresh failed")
		return 1
	}
	return 0
}
