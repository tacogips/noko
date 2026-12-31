#+build darwin
package operations_screen

import "core:fmt"

import appshell "../../appshell"
import x "../../instanceexecution"
import ins "../../instances"
import rh "../../runhost"
import fence "../fence"
import ui "../../../vendor/emaki/odin/gekko/ui"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
LOCAL_TOGGLE :: u8(31)
@(private)
LOCAL_ROW :: f32(28)

@(private)
Local_Screen :: struct {
	active, reconnect, blocked, invalid_selection: bool,
	ticket, failed_revision: u64,
	note: string,
	catalog, history, events, pages: appshell.List,
}

@(private)
local_data :: proc(s: ^Local_Screen, v: ^appshell.View) -> (^Local_Data, bool) {
	data, ok := log_of(v)
	if !ok || data.local == nil || s.reconnect || s.blocked || appshell.view_problem(v) != "" ||
	   (s.failed_revision != 0 && s.failed_revision == appshell.view_revision(v, ID)) {
		return nil, false
	}
	if s.ticket != 0 && (data.local.ticket != s.ticket || appshell.view_acted(v) < s.ticket) {return nil, false}
	return data.local, true
}

@(private)
local_button :: proc(f: ^appshell.Frame, v: ^appshell.View, r: ui.Rect, kind: u8, key: u64, text: string, primary: bool = false) {
	if r.width <= 0 {return}
	fill, ink := v.theme.surface, v.theme.ink
	if primary {fill, ink = v.theme.pill, v.theme.ink_inverse}
	_ = appshell.frame_button(f, r, {kind, key}, text, 8, fill, ink)
}

@(private)
local_toggle :: proc(s: ^Local_Screen, v: ^appshell.View, f: ^appshell.Frame) {
	w := f32(140)
	local_button(f, v, {v.area.left + max(v.area.width - w - LEFT, 0), v.area.top + 8, w, 28},
		LOCAL_TOGGLE, 0, "Overview" if s.active else "Local operations")
}

@(private)
Local_Layout :: struct {
	catalog, history, events: ui.Rect,
}

@(private)
local_layout :: proc(v: ^appshell.View) -> Local_Layout {
	left, top := v.area.left + LEFT, v.area.top
	width := max(v.area.width - 2 * LEFT, 0)
	column := min(width * 0.43, 500)
	rest := max(width - column - 16, 0)
	return {
		catalog = {left, top + 112, column, min(max(v.area.height - 112, 0), 168)},
		history = {left, top + 326, column, max(v.area.height - 326, 0)},
		events = {left + column + 16, top + 216, rest, max(v.area.height - 216, 0)},
	}
}

@(private)
draw_catalog :: proc(s: ^Local_Screen, v: ^appshell.View, f: ^appshell.Frame, d: ^Local_Data, area: ui.Rect) {
	if !appshell.frame_push_clip(f, area) {return}
	defer appshell.frame_pop_clip(f)
	first, end := appshell.list_range(&s.catalog, area, len(d.rows), LOCAL_ROW)
	for i in first ..< end {
		row := &d.rows[i]
		r := appshell.list_row(&s.catalog, area, LOCAL_ROW, i)
		buf: [340]u8
		label := fmt.bprintf(buf[:], "%s / %s · %s", "user" if row.subject.scope == .User else "project",
			ins.text_string(&row.subject.identity), ins.text_string(&row.subject.workflow))
		local_button(f, v, r, u8(Local_Verb.Select), fence.key_make(d.stamp, i), label, row^ == d.selected)
	}
}

@(private)
draw_history :: proc(s: ^Local_Screen, v: ^appshell.View, f: ^appshell.Frame, d: ^Local_Data, area: ui.Rect) {
	if !appshell.frame_push_clip(f, area) {return}
	defer appshell.frame_pop_clip(f)
	first, end := appshell.list_range(&s.history, area, d.inspection.count, LOCAL_ROW)
	for i in first ..< end {
		record := d.inspection.history[i]
		r := appshell.list_row(&s.history, area, LOCAL_ROW, i)
		buf: [128]u8
		text := fmt.bprintf(buf[:], "Run %d · %s", record.session, x.phase_names[record.phase])
		local_button(f, v, r, u8(Local_Verb.History), fence.key_make(d.stamp, i), text, record.session == d.history.session)
	}
}

@(private)
draw_run_events :: proc(s: ^Local_Screen, v: ^appshell.View, f: ^appshell.Frame, d: ^Local_Data, area: ui.Rect) {
	theme := v.theme
	top := v.area.top
	appshell.frame_label(f, "Run events", .Strong, area.left, top + 104, area.width, theme.ink)
	if d.history.session == 0 {
		if d.active_session != 0 {
			line: [150]u8
			stop := fmt.bprintf(line[:], "For Stop, open Instances and verify the prompt names run %d.", d.active_session)
			appshell.frame_label(f, stop, .Small, area.left, top + 150, area.width, theme.ink_secondary)
		}
		appshell.frame_label(f, "Select a retained run.", .Small, area.left, top + 128, area.width, theme.ink_secondary)
		return
	}
	buf: [185]u8
	label := fmt.bprintf(buf[:], "Run %d · revision %d", d.history.session, d.history.revision)
	appshell.frame_label(f, label, .Body, area.left, top + 128, area.width, theme.ink)
	if x.active(d.history.phase) {
		label = fmt.bprintf(buf[:], "Unresolved custody. For Stop, open Instances and verify the prompt names run %d.", d.history.session)
		appshell.frame_label(f, label, .Small, area.left, top + 150, area.width, theme.ink_secondary)
	}
	switch d.page_status {
	case .Pending:
		appshell.frame_label(f, "Run events pending confirmed evidence.", .Small, area.left, top + 178, area.width, theme.ink_secondary)
		return
	case .Unavailable, .Stale:
		appshell.frame_label(f, "Run events unavailable or stale. Select the run again.", .Small, area.left, top + 178, area.width, theme.coral)
		return
	case .Ready:
	}
	key := fence.key_make(d.stamp, 0)
	local_button(f, v, {area.left, top + 161, 65, 26}, u8(Local_Verb.First), key, "First")
	// A frame admits a button only when its entire strong label fits.
	// Reserve space for both the picker and its longer return action.
	local_button(f, v, {area.left + 144, top + 161, min(area.width - 144, 145), 26},
		u8(Local_Verb.Pages), key, "Back to events" if d.picking_page else "Choose page")
	if d.picking_page {
		if !appshell.frame_push_clip(f, area) {return}
		defer appshell.frame_pop_clip(f)
		first, end := appshell.list_range(&s.pages, area, d.page_index.count, LOCAL_ROW)
		for i in first ..< end {
			r := appshell.list_row(&s.pages, area, LOCAL_ROW, i)
			after := d.page_index.after[i]
			text := fmt.bprintf(buf[:], "Page %d · after %d", i + 1, after)
			local_button(f, v, r, u8(Local_Verb.Seek), fence.key_make(d.stamp, i), text, after == d.after)
		}
		return
	}
	if d.page.next_after > d.after {
		local_button(f, v, {area.left + 72, top + 161, 65, 26}, u8(Local_Verb.Next), key, "Next")
	}
	label = fmt.bprintf(buf[:], "After %d · next %d · head %d", d.after, d.page.next_after, d.page.head_revision)
	appshell.frame_label(f, label, .Small, area.left, top + 206, area.width, theme.ink_secondary)
	if d.page.count == 0 {
		appshell.frame_label(f, "End of run events.", .Small, area.left, area.top + 18, area.width, theme.ink_secondary)
		return
	}
	if !appshell.frame_push_clip(f, area) {return}
	defer appshell.frame_pop_clip(f)
	first, end := appshell.list_range(&s.events, area, int(d.page.count), LOCAL_ROW)
	for i in first ..< end {
		row := d.page.rows[i]
		names := rh.event_row_names(row)
		r := appshell.list_row(&s.events, area, LOCAL_ROW, i)
		detail := fmt.bprintf(buf[:], "%d %s %s %s", row.revision, names.kind, names.outcome, names.cause)
		if row.has_key {
			detail = fmt.bprintf(buf[:], "%d %s · step %d attempt %d %s %s",
				row.revision, names.kind, row.serial, row.attempt, names.outcome, names.cause)
		}
		appshell.frame_label(f, detail, .Small, r.left, r.top + 18, r.width, theme.ink)
	}
}

@(private)
draw_confirmation :: proc(v: ^appshell.View, f: ^appshell.Frame, d: ^Local_Data, x_pos, top, width: f32) {
	p := &d.prompt
	buf: [650]u8
	appshell.frame_label(f, "Confirm local run", .Strong, x_pos, top + 106, width, v.theme.ink)
	target := fmt.bprintf(buf[:], "%s / %s / %s · %s", ins.text_string(&p.subject.profile.name),
		"user" if p.subject.scope == .User else "project", ins.text_string(&p.subject.identity),
		ins.text_string(&p.subject.workflow))
	appshell.frame_label(f, target, .Body, x_pos, top + 134, width, v.theme.ink)
	target = fmt.bprintf(buf[:], "Instance revision %d · proposed session %d", p.record.revision, p.record.session)
	appshell.frame_label(f, target, .Body, x_pos, top + 160, width, v.theme.ink)
	appshell.frame_label(f, "Quitting the app requests cancellation of this launch.", .Small,
		x_pos, top + 186, width, v.theme.ink_secondary)
	key := fence.key_make(d.stamp, 0)
	local_button(f, v, {x_pos, top + 204, 105, 32}, u8(Local_Verb.Cancel), key, "Cancel", true)
	local_button(f, v, {x_pos + 117, top + 204, 140, 32}, u8(Local_Verb.Confirm), key, "Confirm Run")
}

@(private)
draw_local :: proc(s: ^Local_Screen, v: ^appshell.View, f: ^appshell.Frame) {
	theme := v.theme
	left, top := v.area.left + LEFT, v.area.top
	width := max(v.area.width - 2 * LEFT, 0)
	appshell.frame_label(f, "Local operations", .Strong, left, top + 67, width, theme.ink)
	local_button(f, v, {v.area.left + max(v.area.width - 94 - LEFT, 0), top + 44, 94, 28},
		u8(Local_Verb.Refresh), 0, "Refresh")
	d, ok := local_data(s, v)
	if !ok {
		text := s.note
		if text == "" {text = appshell.view_problem(v)}
		if text == "" {text = "Waiting for a fresh local view…"}
		appshell.frame_label(f, text, .Body, left, top + 98, width, theme.ink_secondary)
		return
	}
	if d.problem != "" {
		appshell.frame_label(f, d.problem, .Small, left, top + 88, width, theme.coral)
		if len(d.rows) == 0 {return}
	}
	if d.prompt.record.session != 0 {
		draw_confirmation(v, f, d, left, top, width)
		return
	}
	buf: [256]u8
	profile := fmt.bprintf(buf[:], "Profile %s", ins.text_string(&d.profile.name))
	appshell.frame_label(f, profile, .Small, left, top + 106, width, theme.ink_secondary)
	areas := local_layout(v)
	draw_catalog(s, v, f, d, areas.catalog)
	if len(d.rows) == 0 {
		appshell.frame_label(f, "No local instance bindings.", .Body, left, top + 136, width, theme.ink_secondary)
		return
	}
	if d.selected.revision == 0 {return}
	if d.inspection.proposal.record.session != 0 {
		local_button(f, v, {left, top + 279, 210, 30}, u8(Local_Verb.Preview), fence.key_make(d.stamp, 0), "Run selected local instance")
	} else if text := d.inspection.refusal; text != "" {
		switch text {
		case "Unselected": text = "Reload this instance in the CLI before running."
		case "Busy": text = "A run holds this instance. Inspect its exact session."
		case "LaunchNotAuthorized": text = "This plan requires an agent grant. Local Operations runs compute only."
		}
		appshell.frame_label(f, text, .Small, left, top + 295, areas.catalog.width, theme.ink_secondary)
	}
	appshell.frame_label(f, "Retained executions", .Strong, left, top + 323, areas.catalog.width, theme.ink)
	draw_history(s, v, f, d, areas.history)
	draw_run_events(s, v, f, d, areas.events)
	if d.notice != "" {
		appshell.frame_label(f, d.notice, .Small, areas.events.left, top + 88, areas.events.width, theme.ink_secondary)
	}
}

@(private)
post_local :: proc(s: ^Local_Screen, v: ^appshell.View, verb: Local_Verb, key: u64) {
	appshell.view_invalidate(v)
	s.note, s.blocked = "", false
	ticket, posted := appshell.view_post(v, u8(verb), key)
	s.ticket = ticket
	if !posted {
		s.invalid_selection = true
		s.blocked, s.note = true, "Too many requests are waiting. Refresh to try again."
	}
}

@(private)
local_event :: proc(s: ^Local_Screen, v: ^appshell.View, e: appshell.Event) -> bool {
	#partial switch e.kind {
	case .Hidden:
		if s.active {appshell.view_invalidate(v)}
		s.reconnect, s.ticket = s.active, 0
		return s.active
	case .Shown:
		if !s.active || !s.reconnect {return false}
		s.reconnect = false
		verb: Local_Verb = .Reset if s.invalid_selection else .Connect
		s.invalid_selection = false
		post_local(s, v, verb, 0)
		return true
	case .Data:
		if appshell.view_problem(v) != "" {
			s.failed_revision = appshell.view_revision(v, ID)
			s.invalid_selection = true
			if s.active {appshell.view_invalidate(v)}
		}
		if s.active && s.invalid_selection && appshell.view_problem(v) == "" && !s.blocked {
			s.reconnect = true
		}
		return true
	case .Outcome:
		if s.ticket != 0 && e.outcome.ticket == s.ticket && e.outcome.code != u8(Local_Code.Done) {
			s.invalid_selection = true
			s.blocked, s.note = true, "The request is stale or unavailable. Refresh and select again."
		}
		return true
	case .Click:
		if e.target.kind == LOCAL_TOGGLE {
			s.active, s.reconnect = !s.active, false
			post_local(s, v, .Connect if s.active else .Overview, 0)
			return true
		}
		if !s.active {return false}
		if e.target.kind == u8(Local_Verb.Refresh) {
			verb: Local_Verb = .Reset if s.invalid_selection else .Refresh
			s.invalid_selection = false
			post_local(s, v, verb, 0)
			return true
		}
		d, ok := local_data(s, v)
		if !ok || !appshell.view_presented(v) {return false}
		_, key_ok := fence.key_open(e.target.key, d.stamp, fence.MAX_INDEX)
		if !key_ok {return false}
		verb := Local_Verb(e.target.kind)
		#partial switch verb {
		case .Select, .Preview, .Cancel, .Confirm, .History, .First, .Next, .Pages, .Seek:
			if (d.prompt.record.session != 0) != (verb == .Cancel || verb == .Confirm) {return false}
			if verb == .Select || verb == .History || verb == .First || verb == .Next || verb == .Seek {s.events = {}}
			if verb == .Select {s.history = {}}
			if verb == .History || verb == .Select {s.pages = {}}
			post_local(s, v, verb, e.target.key)
			return true
		}
	case .Key:
		if d, ok := local_data(s, v); s.active && ok && d.prompt.record.session != 0 &&
		   (e.key == window.KEY_ESCAPE || e.key == window.KEY_RETURN || e.key == window.KEY_KEYPAD_ENTER) &&
		   !e.repeat && appshell.view_presented(v) {
			post_local(s, v, .Cancel, fence.key_make(d.stamp, 0))
			return true
		}
	case .Scroll:
		if !s.active {return false}
		d, ok := local_data(s, v)
		if !ok || d.prompt.record.session != 0 {return false}
		areas := local_layout(v)
		if ui.rect_contains(areas.catalog, e.point) {
			return appshell.list_scroll(&s.catalog, areas.catalog, len(d.rows), LOCAL_ROW, e)
		}
		if ui.rect_contains(areas.history, e.point) {
			return appshell.list_scroll(&s.history, areas.history, d.inspection.count, LOCAL_ROW, e)
		}
		if d.picking_page {return appshell.list_scroll(&s.pages, areas.events, d.page_index.count, LOCAL_ROW, e)}
		return appshell.list_scroll(&s.events, areas.events, int(d.page.count), LOCAL_ROW, e)
	}
	return false
}

@(private)
refresh_local :: proc(state: rawptr, v: ^appshell.View) {
	s := &((^Screen_State)(state).local)
	if !s.active {return}
	s.ticket, s.blocked, s.note = 0, false, ""
	s.failed_revision = appshell.view_revision(v, ID)
}
