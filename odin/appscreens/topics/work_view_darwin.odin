#+build darwin
package topics_screen

import "core:fmt"

import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"
import appshell "../../appshell"
import appmodel "../../appmodel"
import screenfence "../fence"
import tr "../../taskreconcile"
import trl "../../taskreconcile/local"

@(private)
Work_Target :: enum u8 {
	Open = 16,
	Back,
	First,
	More,
	Row,
	Start,
	Recover,
	Request,
	Allow,
	Cancel,
}

@(private)
work_local :: proc(v: ^appshell.View) -> ^Local_Work {
	if v.shell == nil || v.shell.model.hub == nil {return nil}
	return (^Local_Work)(v.shell.model.hub.env.local_work)
}

@(private)
work_view :: proc(v: ^appshell.View) -> ^Work_View {
	data, ok := data_of(v)
	if !ok || !data.work.ready || appshell.view_problem(v) != "" {return nil}
	local := work_local(v)
	if local == nil || work_epoch(local) != data.work.epoch {return nil}
	return &data.work
}

@(private)
work_button :: proc(v: ^appshell.View, f: ^appshell.Frame, r: ui.Rect, kind: Work_Target, key: u64, label: string) -> bool {
	return appshell.frame_button(f, r, {u8(kind), key}, label, 12, v.theme.subtle, v.theme.ink)
}

@(private)
work_body :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame) -> bool {
	w := work_view(v)
	if w == nil {return false}
	top := v.area.top
	left := v.area.left + 24
	width := v.area.width - 48
	if !w.open {
		work_button(v, f, {left + width - 126, top + 12, 126, 32}, .Open,
			screenfence.key_make(w.stamp, 0), "Local Work")
		return false
	}
	if s.work_stamp != w.stamp {
		s.work_stamp = w.stamp
		s.work_row = 0
		if s.work_prompt != w.prompt.key {
			s.work_list, s.work_prompt = {}, w.prompt.key
		}
	}
	appshell.frame_label(f, "Local Work", .Title, left, top + 34, width - 156, v.theme.ink)
	work_button(v, f, {left + width - 144, top + 12, 144, 32}, .Back, screenfence.key_make(w.stamp, 0), "Back to Topics")
	if w.prompt.key != 0 {
		work_prompt_draw(s, v, f, &w.prompt)
	} else {
		work_list_draw(s, v, f, w)
	}
	return true
}

@(private)
WORK_ROW_HEIGHT :: f32(30)

@(private)
work_list_area :: proc(v: ^appshell.View, reserve: f32) -> ui.Rect {
	return {v.area.left + 24, v.area.top + 94, v.area.width - 48,
		max(0, v.area.height - 94 - reserve)}
}

@(private)
work_prompt_draw :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, prompt: ^Work_Prompt) {
	area := work_list_area(v, 70)
	x, width := area.left, area.width
	appshell.frame_label(f, "Another attempt will execute this ordered suffix once.", .Body,
		x, v.area.top + 71, width, v.theme.ink)
	if appshell.frame_push_clip(f, area) {
		date: [tr.TIMESTAMP_BYTES]u8
		expiry := tr.format_rfc3339(prompt.expires, .Millis, &date)
		numbers: [128]u8
		store := fmt.bprintf(numbers[:], "Store  %016x / %016x / %016x", prompt.store.device, prompt.store.directory, prompt.store.file)
		budget_buf: [80]u8
		budget := fmt.bprintf(budget_buf[:], "Remaining visit budget  %d", prompt.budget)
		labels := []string{"Task", "Source attempt", "Destination attempt", "Next step", "Expires"}
		values := []string{prompt.task, prompt.source, prompt.destination, prompt.next, expiry}
		head := len(labels) + 2
		first, end := appshell.list_range(&s.work_list, area, head + len(prompt.suffix), WORK_ROW_HEIGHT)
		for i in first ..< end {
			row := appshell.list_row(&s.work_list, area, WORK_ROW_HEIGHT, i)
			y := row.top + 20
			switch {
			case i == 0: appshell.frame_label(f, store, .Small, x, y, width, v.theme.ink)
			case i == 1: appshell.frame_label(f, budget, .Body, x, y, width, v.theme.ink)
			case i < head:
				appshell.frame_label(f, labels[i-2], .Small, x, y, 132, v.theme.ink_secondary)
				appshell.frame_label(f, values[i-2], .Body, x + 140, y, width - 140, v.theme.ink)
			case:
				ordinal: [32]u8
				appshell.frame_label(f, fmt.bprintf(ordinal[:], "%d.", i-head+1), .Small, x, y, 52, v.theme.ink_secondary)
				appshell.frame_label(f, prompt.suffix[i-head], .Body, x + 56, y, width - 56, v.theme.ink)
			}
		}
		appshell.frame_pop_clip(f)
	}
	// Cancel is the first control. No Return or generic Yes handler exists.
	y := v.area.top + v.area.height - 55
	if width >= 366 {
		if work_button(v, f, {x, y, 100, 34}, .Cancel, prompt.key, "Cancel") &&
		   work_button(v, f, {x + 112, y, 254, 34}, .Allow, prompt.key, "Allow this continuation once") {
			s.work_drawn = prompt.key
		}
	}
}

@(private)
work_list_draw :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, w: ^Work_View) {
	area := work_list_area(v, 112)
	x, width := area.left, area.width
	hint := ""
	switch w.result {
	case .None:
	case .Refused: hint = "Work was refused."
	case .Waiting: hint = "Waiting for the task answer."
	case .Completed: hint = "Work completed."
	case .Unconfirmed: hint = "Work produced no confirmed result. Inspect the task before requesting again."
	}
	if w.busy {hint = "Work request in progress…"}
	if len(w.rows) == 0 && hint == "" {hint = "No local tasks on this page."}
	appshell.frame_label(f, hint, .Body, x, v.area.top + 71, width, v.theme.ink)
	if appshell.frame_push_clip(f, area) {
		first, end := appshell.list_range(&s.work_list, area, len(w.rows), WORK_ROW_HEIGHT)
		for i in first ..< end {
			row := &w.rows[i]
			r := appshell.list_row(&s.work_list, area, WORK_ROW_HEIGHT, i)
			key := screenfence.key_make(w.stamp, i)
			button := ui.Rect{r.left + r.width - 178, r.top + 1, 178, 27}
			colors := v.theme.subtle if s.work_row == key else ui.Color{}
			appshell.frame_target(f, {r.left, r.top, max(0, r.width - 186), r.height}, {u8(Work_Target.Row), key}, colors)
			appshell.frame_label(f, row.task, .Body, r.left + 8, r.top + 20, r.width - 202, v.theme.ink)
			if !w.busy && button.left > r.left {
				switch row.action {
				case .Start: work_button(v, f, button, .Start, key, "Start")
				case .Recover_Report: work_button(v, f, button, .Recover, key, "Reopen waiting report")
				case .Successor: work_button(v, f, button, .Request, key, "Request successor")
				case .Waiting: appshell.frame_label(f, "Waiting for answer", .Small, button.left + 8, r.top + 20, button.width - 8, v.theme.ink_secondary)
				case .None:
				}
			}
		}
		appshell.frame_pop_clip(f)
	}
	selected, found := screenfence.key_open(s.work_row, w.stamp, len(w.rows))
	if !found {
		for row, i in w.rows {
			if row.action == .Waiting {selected, found = i, true; break}
		}
	}
	if found && w.rows[selected].action == .Waiting {
		work_waiting_draw(v, f, &w.rows[selected], x, width)
	}
	key := screenfence.key_make(w.stamp, 0)
	y := v.area.top + v.area.height - 36
	if w.more && !w.busy {work_button(v, f, {x + width - 96, y, 96, 28}, .More, key, "Next page")}
	if !w.busy {work_button(v, f, {x, y, 96, 28}, .First, key, "First page")}
}

@(private)
work_waiting_draw :: proc(v: ^appshell.View, f: ^appshell.Frame, row: ^trl.Work_Panel_Row, x, width: f32) {
	y := v.area.top + v.area.height - 92
	question: [512]u8
	source: [320]u8
	appshell.frame_label(f, fmt.bprintf(question[:], "%s  %s", row.question, row.question_text), .Body, x, y, width, v.theme.ink)
	appshell.frame_label(f, fmt.bprintf(source[:], "Source session  %s", row.source), .Small, x, y + 20, width, v.theme.ink)
	appshell.frame_label(f, "Use noko task answer with this task and question to schedule it.", .Small,
		x, y + 40, width, v.theme.ink_secondary)
}

@(private)
work_event :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> (handled, redraw: bool) {
	w := work_view(v)
	if e.kind == .Hidden {
		work_hide(work_local(v))
		s.work_shown, s.work_drawn, s.work_ticket = 0, 0, 0
		return false, false
	}
	if e.kind == .Outcome && s.work_ticket != 0 && e.outcome.ticket == s.work_ticket {
		s.work_ticket = 0
		return true, true
	}
	if w == nil {return false, false}
	if e.kind == .Shown && w.open && w.prompt.key != 0 && s.work_drawn == w.prompt.key && s.work_shown != w.prompt.key {
		_, posted := appshell.view_post(v, u8(Work_Verb.Presented), w.prompt.key)
		if posted {s.work_shown = w.prompt.key}
		return true, false
	}
	if e.kind == .Scroll && w.open {
		if w.prompt.key != 0 {
			return true, appshell.list_scroll(&s.work_list, work_list_area(v, 70), 7 + len(w.prompt.suffix), WORK_ROW_HEIGHT, e)
		}
		return true, appshell.list_scroll(&s.work_list, work_list_area(v, 112), len(w.rows), WORK_ROW_HEIGHT, e)
	}
	if e.kind == .Key && w.open {
		if e.key != window.KEY_ESCAPE || e.repeat {return true, false}
		if w.prompt.key != 0 {
			_, posted := appshell.view_post(v, u8(Work_Verb.Cancel), w.prompt.key)
			if !posted {work_hide(work_local(v))}
			return true, true
		}
		work_hide(work_local(v))
		appmodel.hub_refresh(v.shell.model.hub)
		return true, true
	}
	if e.kind != .Click || e.target.kind < u8(Work_Target.Open) || e.target.kind > u8(Work_Target.Cancel) {
		return false, false
	}
	if !appshell.view_presented(v) {return true, false}
	verb: Work_Verb
	kind, key := Work_Target(e.target.kind), e.target.key
	if w.prompt.key != 0 && kind != .Allow && kind != .Cancel && kind != .Back {return true, false}
	switch kind {
	case .Back:
		if key != screenfence.key_make(w.stamp, 0) {return true, false}
		work_hide(work_local(v))
		appmodel.hub_refresh(v.shell.model.hub)
		return true, true
	case .Open: verb = .Open
	case .First: verb = .First
	case .More: verb = .More
	case .Row:
		if _, ok := screenfence.key_open(key, w.stamp, len(w.rows)); !ok {return true, false}
		s.work_row = key
		return true, true
	case .Start: verb = .Start
	case .Recover: verb = .Recover
	case .Request: verb = .Request
	case .Allow, .Cancel:
		if key == 0 || key != w.prompt.key || key != s.work_shown {return true, false}
		verb = .Allow if kind == .Allow else .Cancel
	}
	if s.work_ticket != 0 {return true, false}
	ticket, posted := appshell.view_post(v, u8(verb), key)
	if posted {s.work_ticket = ticket}
	if !posted && verb == .Cancel {
		work_hide(work_local(v))
		return true, true
	}
	return true, posted
}
