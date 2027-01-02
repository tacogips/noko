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
Work_Notice :: enum u8 {
	None, Unsent, Approval_Unsent, Queued, Busy, Refused, Failed, Start_Failed,
	Changed, Unavailable, Stopped, Unsupported, Received, Page, Reviewed,
	Approval_Received, Cancel_Received, Review_Pending, Cancel_Unconfirmed, Unknown,
}

@(private)
Work_Click :: struct {
	verb: Work_Verb,
	key, stamp, epoch, ticket: u64,
	selection: appmodel.Desktop_Stamp,
	notice: Work_Notice,
	previous_result: Work_Result,
	saw_busy: bool,
	pending: bool, // independent Presented or Escape Cancel
}

@(private)
Work_Feedback :: struct {
	ordinary, presented, escape: Work_Click,
	header: Work_Notice,
	selection: appmodel.Desktop_Stamp,
	epoch, revision, failures, blocked_revision, blocked_stamp: u64,
	active, open: bool,
}

@(private)
work_text :: proc(notice: Work_Notice, narrow: bool) -> string {
	switch notice {
	case .None: return ""
	case .Unsent: return "Request not sent." if narrow else "Request not sent. Review and try again."
	case .Approval_Unsent: return "Approval not sent."
	case .Queued: return "Request queued."
	case .Busy: return "Local Work is busy."
	case .Refused: return "Request refused."
	case .Failed: return "Request failed."
	case .Start_Failed: return "Could not start this request."
	case .Changed: return "Local Work changed." if narrow else "Local Work changed. Review again."
	case .Unavailable: return "Local Work unavailable." if narrow else "Local Work unavailable. Review again."
	case .Stopped: return "Request stopped." if narrow else "Request stopped before processing."
	case .Unsupported: return "Local Work unavailable."
	case .Received: return "Request received." if narrow else "Request received. Awaiting result."
	case .Page: return "Page requested." if narrow else "Page requested. Awaiting refresh."
	case .Reviewed: return "Review acknowledged."
	case .Approval_Received: return "Approval received." if narrow else "Approval received. Awaiting result."
	case .Cancel_Received: return "Cancel received." if narrow else "Cancel received. Awaiting result."
	case .Review_Pending: return "Review pending."
	case .Cancel_Unconfirmed: return "Cancel unconfirmed." if narrow else "Cancellation could not be confirmed."
	case .Unknown: return "Result unknown." if narrow else "Result unknown. Inspect Local Work."
	}
	return ""
}

@(private)
work_local :: proc(v: ^appshell.View) -> ^Local_Work {
	if v.shell == nil || v.shell.model.hub == nil {return nil}
	return (^Local_Work)(v.shell.model.hub.env.local_work)
}

@(private)
work_view :: proc(v: ^appshell.View) -> ^Work_View {
	data, ok := data_of(v)
	if !ok || !data.work.ready || data.work.stamp == 0 || !detail_healthy(v) {return nil}
	local := work_local(v)
	if local == nil || data.work.epoch == 0 || work_epoch(local) != data.work.epoch {return nil}
	return &data.work
}

// Drop all subject identity and controls. The revision fence outlives the
// notice so a healthy Unchanged cannot restore a retained publication.
@(private)
work_clear :: proc(s: ^Screen_State, notice: Work_Notice = .None) {
	feedback := &s.work_feedback
	feedback.ordinary, feedback.presented, feedback.escape = {}, {}, {}
	feedback.active, feedback.open = false, false
	feedback.selection, feedback.epoch, feedback.header = {}, 0, notice
	s.work_list = {}
	s.work_stamp, s.work_row, s.work_prompt, s.work_drawn, s.work_shown, s.work_ticket = 0, 0, 0, 0, 0, 0
}

@(private)
work_observe :: proc(s: ^Screen_State, v: ^appshell.View) -> (w: ^Work_View, revoked: bool) {
	feedback := &s.work_feedback
	revision := appshell.view_revision(v, ID)
	failures := detail_failures(v)
	if !detail_healthy(v) || failures != feedback.failures && revision == feedback.revision {
		feedback.blocked_revision = revision
	}
	feedback.revision, feedback.failures = revision, failures
	w = work_view(v)
	if w != nil {
		if revision == feedback.blocked_revision || w.stamp == feedback.blocked_stamp {
			w = nil
		} else {
			feedback.blocked_revision, feedback.blocked_stamp = 0, 0
		}
	}
	if feedback.active && (w == nil || feedback.open && !w.open ||
	   !appshell.view_current(v) || v.selection != feedback.selection || w.epoch != feedback.epoch) {
		// A new, closed page can already be the current publication after
		// the source drops the old owner. Its Open key is independent.
		if w == nil || w.open {
			feedback.blocked_revision = revision
			w = nil
		}
		work_clear(s, .Unavailable)
		return w, true
	}
	if w != nil && w.open {
		feedback.active, feedback.open = true, true
		feedback.selection, feedback.epoch = v.selection, w.epoch
		feedback.header = .None
		click := &feedback.ordinary
		if work_submission(click.verb) && work_read_after(v, click^) && w.busy {
			click.saw_busy = true
		}
		// A different proposal owns its own review and feedback. Keep any
		// outstanding correlation until the matching outcome is retired.
		if w.prompt.key != 0 && w.prompt.key != s.work_prompt {
			if !work_exact(feedback.presented, w) && !feedback.presented.pending {feedback.presented = {}}
			if !work_exact(feedback.escape, w) {feedback.escape.notice = .None}
			if s.work_ticket == 0 && !work_exact(click^, w) {click^ = {}}
		}
	}
	return w, false
}

@(private)
work_submission :: proc(verb: Work_Verb) -> bool {
	return verb == .Start || verb == .Recover || verb == .Request
}

@(private)
work_exact :: proc(click: Work_Click, w: ^Work_View) -> bool {
	if w == nil || click.epoch != w.epoch {return false}
	switch click.verb {
	case .None: return false
	case .Open: return !w.open && click.key == screenfence.key_make(w.stamp, 0)
	case .First, .More: return w.open && w.prompt.key == 0 && click.key == screenfence.key_make(w.stamp, 0)
	case .Start, .Recover, .Request:
		if !w.open || w.prompt.key != 0 {return false}
		index, valid := screenfence.key_open(click.key, w.stamp, len(w.rows))
		return valid && work_verb(w.rows[index].action) == click.verb
	case .Presented, .Allow, .Cancel: return w.open && click.key != 0 && click.key == w.prompt.key
	}
	return false
}

@(private)
work_read_after :: proc(v: ^appshell.View, click: Work_Click) -> bool {
	return click.ticket != 0 && appshell.view_acted(v) >= click.ticket
}

@(private)
work_result_after :: proc(v: ^appshell.View, w: ^Work_View, click: Work_Click) -> bool {
	return work_read_after(v, click) && !w.busy && w.result != .None && w.prompt.key == 0 &&
		(click.notice != .Queued || click.saw_busy || w.result != click.previous_result)
}

@(private)
work_notice :: proc(s: ^Screen_State, v: ^appshell.View, w: ^Work_View) -> Work_Notice {
	feedback := &s.work_feedback
	if feedback.header != .None {return feedback.header}
	if w == nil {return .None}
	for click in ([3]Work_Click{feedback.escape, feedback.ordinary, feedback.presented}) {
		#partial switch click.notice {
		case .None: continue
		case .Queued:
			if work_submission(click.verb) && (work_result_after(v, w, click) ||
			   work_read_after(v, click) && w.prompt.key != 0) {continue}
			return .Queued
		case .Received, .Approval_Received, .Cancel_Received:
			if work_result_after(v, w, click) {continue}
			if click.notice == .Received && work_read_after(v, click) && w.prompt.key != 0 {continue}
			return click.notice
		case .Page:
			if !work_read_after(v, click) || (click.verb == .Open && !w.open) ||
			   (click.verb != .Open && w.stamp == click.stamp) {return .Page}
		case .Start_Failed:
			// A failed submission can clear a previous result and advance the
			// stamp. The failure belongs to the request, without a row label.
			if w.open && w.prompt.key == 0 {return .Start_Failed}
		case .Busy, .Refused, .Failed, .Changed, .Stopped, .Unsupported, .Unknown:
			return click.notice
		case:
			if work_exact(click, w) {return click.notice}
		}
	}
	return .None
}

@(private)
work_button :: proc(v: ^appshell.View, f: ^appshell.Frame, r: ui.Rect, kind: Work_Target, key: u64, label: string) -> bool {
	return appshell.frame_button(f, r, {u8(kind), key}, label, 12, v.theme.subtle, v.theme.ink)
}

@(private)
WORK_OPEN_WIDTH :: f32(126)

@(private)
work_body :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, w: ^Work_View) -> bool {
	if w == nil {return false}
	top := v.area.top
	left := v.area.left + 24
	width := v.area.width - 48
	if !w.open {
		work_button(v, f, {left + width - WORK_OPEN_WIDTH, top + 12, WORK_OPEN_WIDTH, 32}, .Open,
			screenfence.key_make(w.stamp, 0), "Local Work")
		return false
	}
	if s.work_stamp != w.stamp {
		s.work_stamp = w.stamp
		s.work_row = 0
		if s.work_prompt != w.prompt.key {
			s.work_list, s.work_prompt = {}, w.prompt.key
			s.work_shown = 0
		}
	}
	labels := f.label_count
	appshell.frame_label(f, "Local Work", .Title, left, top + 34, width - 156, v.theme.ink)
	title := f.label_count > labels
	back := work_button(v, f, {left + width - 144, top + 12, 144, 32}, .Back,
		screenfence.key_make(w.stamp, 0), "Back to Topics")
	if w.prompt.key != 0 {
		work_prompt_draw(s, v, f, &w.prompt, work_notice(s, v, w), title && back)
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
work_rows_area :: proc(v: ^appshell.View) -> ui.Rect {
	area := work_list_area(v, 112)
	area.top += 18
	area.height = max(0, area.height - 18)
	return area
}

@(private)
work_prompt_draw :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, prompt: ^Work_Prompt, notice: Work_Notice, heading: bool) {
	area := work_list_area(v, 70)
	x, width := area.left, area.width
	notice_width := width - 312
	appshell.frame_label(f, work_text(notice, notice_width < 230), .Small,
		x + 156, v.area.top + 34, notice_width, v.theme.ink_secondary)
	dropped, labels := f.dropped, f.label_count
	appshell.frame_label(f, "Another attempt will execute this ordered suffix once.", .Body,
		x, v.area.top + 71, width, v.theme.ink)
	warning := f.label_count > labels
	review := false
	if appshell.frame_push_clip(f, area) {
		clip := f.clips[f.depth-1]
		date: [tr.TIMESTAMP_BYTES]u8
		expiry := tr.format_rfc3339(prompt.expires, .Millis, &date)
		numbers: [128]u8
		store := fmt.bprintf(numbers[:], "Store  %016x / %016x / %016x", prompt.store.device, prompt.store.directory, prompt.store.file)
		budget_buf: [80]u8
		budget := fmt.bprintf(budget_buf[:], "Remaining visit budget  %d", prompt.budget)
		first, end := appshell.list_range(&s.work_list, area, 3 + len(prompt.lines), WORK_ROW_HEIGHT)
		for i in first ..< end {
			row := appshell.list_row(&s.work_list, area, WORK_ROW_HEIGHT, i)
			y := row.top + 20
			switch i {
			case 0: appshell.frame_label(f, store, .Small, x, y, width, v.theme.ink)
			case 1: appshell.frame_label(f, budget, .Body, x, y, width, v.theme.ink)
			case 2:
				appshell.frame_label(f, "Expires (UTC)", .Small, x, y, 132, v.theme.ink_secondary)
				appshell.frame_label(f, expiry, .Body, x + 140, y, width - 140, v.theme.ink)
			case:
				line := prompt.lines[i-3]
				label := line.label
				ordinal: [32]u8
				if line.ordinal != 0 {label = fmt.bprintf(ordinal[:], "%d.", line.ordinal)}
				appshell.frame_label(f, label, .Small, x, y, 132, v.theme.ink_secondary)
				appshell.frame_label(f, line.value, .Body, x + 140, y, width - 140, v.theme.ink)
			}
		}
		appshell.frame_pop_clip(f)
		review = first < end && clip == area && f.dropped == dropped
	}
	// Cancel is the first control. No Return or generic Yes handler exists.
	y := v.area.top + v.area.height - 55
	if work_button(v, f, {x, y, 100, 34}, .Cancel, prompt.key, "Cancel") &&
	   heading && warning && review && width >= 600 && area.height >= 8 * WORK_ROW_HEIGHT {
		allow := ui.Rect{x + 112, y, 254, 34}
		label :: "Allow this continuation once"
		escape := s.work_feedback.escape
		if s.work_shown == prompt.key && s.work_ticket == 0 && !(escape.pending && escape.key == prompt.key) {
			if work_button(v, f, allow, .Allow, prompt.key, label) {s.work_drawn = prompt.key}
		} else {
			before_allow := f.label_count
			appshell.frame_label(f, label, .Strong, allow.left + 12, y + 22, allow.width - 14, v.theme.ink_secondary)
			if f.label_count > before_allow {s.work_drawn = prompt.key}
		}
	}
}

@(private)
work_list_draw :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, w: ^Work_View) {
	area := work_rows_area(v)
	x, width := area.left, area.width
	notice := work_notice(s, v, w)
	hint := ""
	switch w.result {
	case .None:
	case .Refused: hint = "Work was refused."
	case .Waiting: hint = "Waiting for the task answer."
	case .Completed: hint = "Work completed."
	case .Unconfirmed: hint = "Work produced no confirmed result. Inspect the task before requesting again."
	}
	click := s.work_feedback.ordinary
	if work_submission(click.verb) && !work_result_after(v, w, click) &&
	   (s.work_ticket != 0 || click.notice == .Received && !work_read_after(v, click)) {
		hint = "" // The old result cannot answer the new submission.
	}
	if w.busy {hint = "Work request in progress…"}
	if len(w.rows) == 0 && hint == "" && notice == .None {hint = "No local tasks on this page."}
	baseline := v.area.top + 71
	if notice != .None {
		appshell.frame_label(f, work_text(notice, width < 260), .Body, x, baseline, width, v.theme.ink)
		baseline += 18
	}
	appshell.frame_label(f, hint, .Body, x, baseline, width, v.theme.ink)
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
work_click :: proc(v: ^appshell.View, w: ^Work_View, verb: Work_Verb, key: u64) -> Work_Click {
	return {verb = verb, key = key, stamp = w.stamp, epoch = w.epoch, selection = v.selection,
		previous_result = w.result}
}

@(private)
work_matches :: proc(v: ^appshell.View, click: Work_Click, outcome: appmodel.Outcome) -> bool {
	return click.ticket != 0 && click.ticket == outcome.ticket && outcome.section == v.section &&
		click.key == outcome.key && click.selection == outcome.selection
}

@(private)
work_outcome_notice :: proc(verb: Work_Verb, code: u8) -> Work_Notice {
	switch code {
	case appmodel.CODE_STOPPED: return .Stopped
	case appmodel.CODE_UNSUPPORTED: return .Unsupported
	case u8(Act_Code.Gone): return .Changed
	case u8(Act_Code.Busy): return .Busy
	case u8(Act_Code.Refused): return .Refused
	case u8(Act_Code.Failed): return .Start_Failed if work_submission(verb) else .Failed
	case u8(Act_Code.Requested):
		if work_submission(verb) {return .Received}
	case u8(Act_Code.Done):
		#partial switch verb {
		case .Open, .First, .More: return .Page
		case .Presented: return .Reviewed
		case .Allow: return .Approval_Received
		case .Cancel: return .Cancel_Received
		}
	}
	return .Unknown
}

@(private)
work_outcome :: proc(s: ^Screen_State, v: ^appshell.View, w: ^Work_View, outcome: appmodel.Outcome) -> bool {
	feedback := &s.work_feedback
	click: ^Work_Click
	if s.work_ticket != 0 && work_matches(v, feedback.ordinary, outcome) {
		s.work_ticket = 0
		click = &feedback.ordinary
	} else if feedback.presented.pending && work_matches(v, feedback.presented, outcome) {
		click = &feedback.presented
	} else if feedback.escape.pending && work_matches(v, feedback.escape, outcome) {
		click = &feedback.escape
	} else {return false}
	click.pending = false
	if w == nil || !appshell.view_current(v) || click.selection != v.selection ||
	   click.epoch != w.epoch || click.notice == .None {
		click^ = {}
		return true
	}
	exact := work_exact(click^, w)
	notice := work_outcome_notice(click.verb, outcome.code)
	if click.verb == .Presented {
		// A different prompt has its own Shown and acknowledgement.
		if !exact {
			click^ = {}
			return true
		}
		if notice == .Reviewed {s.work_shown = click.key}
	} else if (click.verb == .Allow || click.verb == .Cancel) && exact &&
	          (notice == .Approval_Received || notice == .Cancel_Received) {
		s.work_shown = 0
	}
	if !exact && w.prompt.key != 0 && notice != .Received {
		// A new proposal supersedes feedback tied to the previous subject.
		click^ = {}
	} else if notice == .Changed && (exact || !work_read_after(v, click^)) {
		// Gone is itself a revocation observation. A publication of unrelated
		// Topics data carrying this same Work stamp cannot restore the subject.
		feedback.blocked_revision = appshell.view_revision(v, ID)
		feedback.blocked_stamp = w.stamp
		work_clear(s, .Changed)
	} else {
		click.notice = notice
	}
	appshell.view_invalidate(v)
	return true
}

@(private)
work_review_shown :: proc(s: ^Screen_State, v: ^appshell.View, w: ^Work_View) -> bool {
	if !w.open || w.prompt.key == 0 || s.work_drawn != w.prompt.key || s.work_shown == w.prompt.key ||
	   !appshell.view_presented(v) {return false}
	presented := &s.work_feedback.presented
	if work_exact(presented^, w) && (presented.pending || presented.notice != .Review_Pending) {return false}
	click := work_click(v, w, .Presented, w.prompt.key)
	click.ticket, click.pending = appshell.view_post(v, u8(click.verb), click.key)
	click.pending = click.pending && click.ticket != 0
	click.notice = .Review_Pending
	changed := click != presented^
	presented^ = click
	if changed {appshell.view_invalidate(v)}
	return changed
}

@(private)
work_hide_panel :: proc(s: ^Screen_State, v: ^appshell.View, notice: Work_Notice = .None) {
	work_hide(work_local(v))
	work_clear(s, notice)
	appshell.view_invalidate(v)
}

@(private)
work_escape_prompt :: proc(s: ^Screen_State, v: ^appshell.View, w: ^Work_View) -> bool {
	feedback := &s.work_feedback
	if feedback.escape.pending && work_exact(feedback.escape, w) {return false}
	click := work_click(v, w, .Cancel, w.prompt.key)
	posted: bool
	click.ticket, posted = appshell.view_post(v, u8(click.verb), click.key)
	if !posted || click.ticket == 0 {
		work_hide_panel(s, v, .Cancel_Unconfirmed)
		return true
	}
	click.pending, click.notice = true, .Queued
	feedback.escape = click
	feedback.ordinary.notice = .None
	appshell.view_invalidate(v)
	return true
}

@(private)
work_event :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> (handled, redraw: bool) {
	feedback := &s.work_feedback
	if e.kind == .Hidden {
		changed := feedback.active && v.section == v.shell.active &&
			(!appshell.view_current(v) || v.selection != feedback.selection)
		work_hide(work_local(v))
		work_clear(s, .Changed if changed else .None)
		return false, changed
	}
	w, revoked := work_observe(s, v)
	if revoked {appshell.view_invalidate(v)}
	if e.kind == .Outcome {
		if work_outcome(s, v, w, e.outcome) {return true, true}
		return false, revoked
	}
	if e.kind == .Data {return false, revoked}
	if w == nil {return false, revoked}
	if e.kind == .Shown {return false, work_review_shown(s, v, w)}
	if e.kind == .Scroll && w.open {
		if w.prompt.key != 0 {
			return true, appshell.list_scroll(&s.work_list, work_list_area(v, 70), 3 + len(w.prompt.lines), WORK_ROW_HEIGHT, e)
		}
		return true, appshell.list_scroll(&s.work_list, work_rows_area(v), len(w.rows), WORK_ROW_HEIGHT, e)
	}
	if e.kind == .Key && w.open {
		if e.key != window.KEY_ESCAPE || e.repeat {return true, false}
		if w.prompt.key != 0 {return true, work_escape_prompt(s, v, w)}
		work_hide_panel(s, v)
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
		if !w.open || key != screenfence.key_make(w.stamp, 0) {return true, false}
		work_hide_panel(s, v)
		appmodel.hub_refresh(v.shell.model.hub)
		return true, true
	case .Open: verb = .Open
	case .First: verb = .First
	case .More: verb = .More
	case .Row:
		if !w.open {return true, false}
		if _, ok := screenfence.key_open(key, w.stamp, len(w.rows)); !ok {return true, false}
		s.work_row = key
		return true, true
	case .Start: verb = .Start
	case .Recover: verb = .Recover
	case .Request: verb = .Request
	case .Allow, .Cancel:
		if kind == .Allow && (key != s.work_shown || key != s.work_drawn ||
		   feedback.escape.pending && work_exact(feedback.escape, w)) {return true, false}
		verb = .Allow if kind == .Allow else .Cancel
	}
	if s.work_ticket != 0 {return true, false}
	click := work_click(v, w, verb, key)
	if !work_exact(click, w) {return true, false}
	if w.busy && (work_submission(verb) || verb == .First || verb == .More) {return true, false}
	if verb == .More && !w.more {return true, false}
	posted: bool
	click.ticket, posted = appshell.view_post(v, u8(verb), key)
	if posted && click.ticket != 0 {
		s.work_ticket = click.ticket
		click.notice = .Queued
	} else if verb == .Cancel {
		work_hide_panel(s, v, .Cancel_Unconfirmed)
		return true, true
	} else {
		click.ticket = 0
		click.notice = .Approval_Unsent if verb == .Allow else .Unsent
	}
	feedback.ordinary = click
	feedback.escape.notice, feedback.header = .None, .None
	feedback.active, feedback.open = true, w.open
	feedback.selection, feedback.epoch = v.selection, w.epoch
	appshell.view_invalidate(v)
	return true, true
}
