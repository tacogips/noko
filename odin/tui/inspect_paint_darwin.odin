#+build darwin
package tui

import "core:fmt"
import input "../terminalinput"
import tc "../tuicontrol"
import ui "../../vendor/neko"

@(private)
inspect_paint :: proc(s: ^ui.Screen, v: ^Inspect_View) {
	title, below := ui.split(ui.begin(s), .Vertical, 1)
	title_buf: [96]u8
	ui.line(s, title, fmt.bprintf(title_buf[:], "Noko   %s", INSPECT_NAMES[v.stamp.pane]), .Title)
	line, body := ui.split(below, .Vertical, 1)
	area, footer := ui.split(body, .Vertical, max(0, body.h - 1))
	if v.stamp.pane == .Menu {
		first, end := ui.visible(&v.root, len(INSPECT_NAMES) - 1, area.h)
		for i in first ..< end {ui.list_row(s, area, v.root, i, INSPECT_NAMES[tc.Inspect_Pane(i + 1)])}
	} else {
		pos := inspect_position(v)
		note := ""
		switch {
		case v.disconnected: note = "Reader disconnected. Press r to retry."
		case v.loading: note = "Reading"
		case v.status == .Unconfigured: note = "Unconfigured"
		case v.status == .Empty: note = "Empty"
		case v.status == .Refused: note = "Read refused. Press r to reload."
		case v.status == .Busy: note = "Busy. Press r to retry."
		case v.status == .Failed: note = "Read failed. Press r to retry."
		case v.status == .Removed: note = "Selection changed. Press r to reload."
		case v.status == .Truncated: note = "Truncated"
		case v.count == 0: note = "No matching rows"
		}
		ui.line(s, line, note, .Muted)
		if v.page != nil {
			first, end := ui.visible(&pos.list, v.count, area.h)
			for i in first ..< end {ui.list_row(s, area, pos.list, i, v.page.rows[v.visible[i]].text)}
		}
		if pos.filter_len > 0 && v.keys.focus == .Browse {
			_, rest := ui.split(line, .Horizontal, min(line.w, len(note) + 3))
			text: [input.MAX_TEXT + 10]u8
			ui.line(s, rest, fmt.bprintf(text[:], "Filter %s", string(pos.filter[:pos.filter_len])), .Muted)
		}
	}
	paint_footer(s, footer, &v.keys, "j/k move   Enter open   b back   / filter   r refresh   q quit")
}
