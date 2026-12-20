package tui

import "core:fmt"
import ui "../../vendor/neko"
import tty "../../vendor/neko/tty"
import host "../runhost"

HELP :: "noko tui --store ROOT --run-id ID\n  j/k move   r refresh   q quit   Redirect output for a plain snapshot."

paint :: proc(s: ^ui.Screen, list: ^ui.List, v: ^host.View, interactive := true) {
	buf: [160]byte
	title, rest := ui.split(ui.begin(s), .Vertical, 1)
	status := fmt.bprintf(buf[:], "Noko   Run %d   revision %d", v.identity.run_id, v.revision)
	ui.line(s, title, status, .Title)
	stats, below := ui.split(rest, .Vertical, 1)
	cause := "Running"
	if v.has_terminal {cause = fmt.bprintf(buf[128:], "%v", v.terminal.cause)}
	ui.line(s, stats, fmt.bprintf(buf[:128], "%s   steps %d   active %d   receipts %d",
	        cause, v.used, v.active_count, v.receipt_count), .Accent)
	rows, footer := ui.split(below, .Vertical, max(0, below.h-1) if interactive else below.h)
	a, b := ui.visible(list, v.receipt_count, rows.h)
	for i in a..<b {
		r := &v.receipts[i]
		text := fmt.bprintf(buf[:], "Attempt %d   %v   rev %d   %d bytes",
		                    r.attempt, r.disposition, r.revision, r.output.size)
		ui.list_row(s, rows, list^, i, text)
	}
	if v.receipt_count == 0 {ui.line(s, rows, "No receipts", .Muted)}
	ui.line(s, footer, "j/k move   r refresh   q quit", .Muted)
}

watch :: proc(t: ^tty.Session, s: ^ui.Screen, tail: []string, report: ^host.Report) -> int {
	list: ui.List
	keys: [64]byte
	redraw := true
	for {
		w, h, ok := tty.size()
		if !ok {return 1}
		if redraw || w != s.width || h != s.height {
			if !ui.resize(s, w, h) {return 1}
			paint(s, &list, &report.view)
			if !tty.draw(t, s, true) {return 1}
			redraw = false
		}
		n, read_ok := tty.read(t, keys[:])
		if !read_ok {return 1}
		refresh := false
		for key in keys[:n] {
			switch key {
			case 3, 4, 'q': return 0
			case 'j': list.selected += 1
			case 'k': list.selected = max(0, list.selected-1)
			case 'r': refresh = true
			case: continue
			}
			redraw = true
		}
		if refresh && host.status_snapshot(tail, report) != 0 {return 1}
	}
}

process_main :: proc(tail: []string) -> int {
	if len(tail) == 1 && tail[0] == "--help" {
		fmt.println(HELP)
		return 0
	}
	report: host.Report
	rc := host.status_snapshot(tail, &report)
	if rc != 0 {
		fmt.eprintln(HELP if rc == 2 else "noko tui: cannot read workflow status")
		return rc
	}
	s: ui.Screen
	defer ui.destroy(&s)
	t: tty.Session
	if !tty.available() {
		if !ui.resize(&s, 80, 2+max(1, report.view.receipt_count)) {return 1}
		list: ui.List
		paint(&s, &list, &report.view, false)
		if !tty.draw(&t, &s, false) {return 1}
		return 0
	}
	if !tty.open(&t) {return 1}
	result := watch(&t, &s, tail, &report)
	if !tty.close(&t) || result != 0 {
		fmt.eprintln("noko tui: terminal or status refresh failed")
		return 1
	}
	return 0
}
