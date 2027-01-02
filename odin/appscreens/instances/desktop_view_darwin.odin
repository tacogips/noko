#+build darwin
package instances_screen

import "core:fmt"
import "core:mem"
import "core:strings"
import aa "../../agentaccess"
import local "../../instanceexecution/local"
import pv "../../providers"
import ms "../../modelswitch"
import app "../../appmodel"
import shell "../../appshell"
import x "../../instanceexecution"
import jobs "../../desktopjobs"
import dl "../../desktoplaunch"
import ins "../../instances"
import ui "../../../vendor/emaki/odin/gekko/ui"

// Main-thread adapters supplied by the shell composition. The picker and
// model editor transfer allocator-owned results. The grant editor returns the
// exact authorized-tail operands encoded as NUL-terminated tokens, including
// the explicit authorization grammar for preflight as data only.
Desktop_UI :: struct {
	user: rawptr,
	choose_definition: proc(user: rawptr, view: ^shell.View, allocator: mem.Allocator) -> (string, bool),
	choose_grant: proc(user: rawptr, view: ^shell.View, stamp: app.Desktop_Stamp, allocator: mem.Allocator) -> ([]u8, bool),
	open_timeline: proc(user: rawptr, view: ^shell.View, run: app.Run_Reference) -> bool,
}

@(private)
Desktop_View :: struct {
	ui: Desktop_UI, // lifetime: borrowed through shell destroy
	ticket: u64,
	key: app.Desktop_Key,
	stamp: app.Desktop_Stamp,
	selected: u64, // session number only within the current binding
	access_at: int,
}

// Called after shell_create and before the shell is presented. Only this
// screen's state changes. The adapters and their user outlive the shell.
bind_desktop :: proc(sh: ^shell.Shell, adapters: Desktop_UI) -> bool {
	if sh == nil {return false}
	for i in 0 ..< sh.count {
		if sh.screens[i].source.id != ID {continue}
		s := (^Screen_State)(sh.states[i])
		if s == nil {return false}
		s.desktop.ui = adapters
		return true
	}
	return false
}

@(private)
DESK_RUN :: u8(31)
@(private)
DESK_CONCURRENT :: u8(32)
@(private)
DESK_RELOAD :: u8(33)
@(private)
DESK_AGENT_RUN :: u8(34)
@(private)
DESK_AGENT_CONCURRENT :: u8(35)
@(private)
DESK_AUTHORIZE :: u8(36)
@(private)
DESK_DISMISS :: u8(37)
@(private)
DESK_PREV_SESSION :: u8(38)
@(private)
DESK_NEXT_SESSION :: u8(39)
@(private)
DESK_STOP :: u8(40)
@(private)
DESK_OPEN :: u8(41)
@(private)
DESK_PREV_ACCESS :: u8(42)
@(private)
DESK_NEXT_ACCESS :: u8(43)

@(private)
desktop_visible :: proc(s: ^Screen_State, data: ^Data) -> bool {
	return data.desktop.generation != 0 && detailed(s, data)
}

@(private)
selected_ordinal :: proc(s: ^Desktop_View, d: ^Desktop_Data) -> u64 {
	for run, i in d.history[:d.count] {
		if run.session == s.selected {return u64(i+1)}
	}
	return 1 if d.count > 0 else 0
}

@(private)
draw_desktop_button :: proc(f: ^shell.Frame, v: ^shell.View, x, y, width: f32, kind: u8, key: u64, title: string) {
	_ = shell.frame_button(f, {x, y, width, 24}, {kind, key}, title, 12, v.theme.pill, v.theme.ink_inverse)
}

@(private)
draw_desktop_detail :: proc(s: ^Screen_State, v: ^shell.View, f: ^shell.Frame, data: ^Data, panel: ui.Rect) {
	d := &data.desktop
	s.desktop.stamp = d.stamp
	index, ok := selected_index(s, data)
	if !ok {return}
	row := &data.rows[index]
	x0, width := panel.left + 24, panel.width - 48
	text: [512]u8
	head := fmt.bprintf(text[:], "%s · %s · %s · row revision %d",
		ins.text_string(&row.workflow), scope_title(row.scope), ins.text_string(&row.identity), row.revision)
	shell.frame_label(f, head, .Strong, x0, panel.top + 18, width, v.theme.ink)
	if d.preview_id != 0 {
		draw_desktop_review(s, v, f, d, panel)
		return
	}
	version := "No definition selected."
	if d.binding.selected {
		version = fmt.bprintf(text[:], "Selected %x / %x", d.binding.digests.revision, d.binding.digests.instance)
	}
	shell.frame_label(f, version, .Small, x0, panel.top + 35, width, v.theme.ink_secondary)
	rt := app.hub_env(v.shell.model.hub).desktop
	if s.desktop.ticket == 0 && app.desktop_launch_ready(rt) {
		if d.binding.selected {
			draw_desktop_button(f, v, x0, panel.top + 42, 78, DESK_RUN, d.generation, "Run")
			draw_desktop_button(f, v, x0+84, panel.top + 42, 146, DESK_CONCURRENT, d.generation, "Run concurrently")
		}
		if s.desktop.ui.choose_definition != nil {
			draw_desktop_button(f, v, x0+236, panel.top + 42, 174, DESK_RELOAD, d.generation, "Reload for future runs")
		}
		if s.desktop.ui.choose_grant != nil && d.binding.selected && len(data.models) != 0 {
			draw_desktop_button(f, v, x0, panel.top + 70, 146, DESK_AGENT_RUN, d.generation, "Run with agent")
			draw_desktop_button(f, v, x0+152, panel.top + 70, 221, DESK_AGENT_CONCURRENT, d.generation, "Run concurrently with agent")
		}
	}
	at := selected_ordinal(&s.desktop, d)
	if at == 0 {
		shell.frame_label(f, "No sessions yet.", .Small, x0, panel.top + 112, width, v.theme.ink_secondary)
		return
	}
	record := &d.history[at-1]
	line := fmt.bprintf(text[:], "Session %d · %s · %d of %d · revision %d",
		record.session, x.phase_names[record.phase], at, d.count, record.revision)
	shell.frame_label(f, line, .Small, x0, panel.top + 108, width, v.theme.ink)
	line = fmt.bprintf(text[:], "Pinned %x / %x", record.selected.revision, record.selected.instance)
	shell.frame_label(f, line, .Small, x0, panel.top + 125, width, v.theme.ink_secondary)
	if s.desktop.ticket != 0 {return}
	y := panel.top + 133
	if at > 1 {draw_desktop_button(f, v, x0, y, 78, DESK_PREV_SESSION, at-1, "Newer")}
	if at < u64(d.count) {draw_desktop_button(f, v, x0+84, y, 78, DESK_NEXT_SESSION, at+1, "Older")}
	if x.active(record.phase) {
		draw_desktop_button(f, v, x0+168, y, 132, DESK_STOP, at, "Stop this session")
	}
	if s.desktop.ui.open_timeline != nil {
		draw_desktop_button(f, v, x0+306, y, 132, DESK_OPEN, at, "Open Timeline")
	}
	variants: [256]u8
	n := copy(variants[:], "Recent sessions")
	for record in d.history[:min(d.count, MAX_RUNS)] {
		n += len(fmt.bprintf(variants[n:], "   %d %s", record.session, x.phase_names[record.phase]))
	}
	shell.frame_label(f, string(variants[:n]), .Small, x0, panel.top + 172, width, v.theme.ink_secondary)
}

@(private)
review_mode :: proc(mode: app.Desktop_Mode) -> string {
	#partial switch mode {
	case .Instance_Run: return "Run"
	case .Instance_Concurrent: return "Run concurrently"
	case .Instance_Reload: return "Reload for future runs"
	}
	return ""
}

@(private)
draw_desktop_review :: proc(s: ^Screen_State, v: ^shell.View, f: ^shell.Frame, d: ^Desktop_Data, panel: ui.Rect) {
	review := &d.review
	text: [1100]u8
	x0, width := panel.left + 24, panel.width - 48
	line := fmt.bprintf(text[:], "%s · %d active · %d steps · %d ms",
		review_mode(review.choice.mode), review.choice.active_count, review.steps, review.deadline_ms)
	shell.frame_label(f, line, .Small, x0, panel.top + 36, width, v.theme.ink)
	line = fmt.bprintf(text[:], "Reviewed %x / %x", review.selected.revision, review.selected.instance)
	shell.frame_label(f, line, .Small, x0, panel.top + 52, width, v.theme.ink_secondary)
	y := panel.top + 70
	total := review_lines(review)
	begin := min(s.desktop.access_at, max(total - 1, 0))
	for i in begin ..< min(begin + 3, total) {
		entry, full := review_line(review, i, text[:])
		color := v.theme.coral if full else v.theme.ink
		shell.frame_label(f, entry, .Small, x0, y, width, color)
		y += 16
	}
	if s.desktop.ticket != 0 {return}
	y = panel.top + 133
	if begin > 0 {draw_desktop_button(f, v, x0, y, 72, DESK_PREV_ACCESS, u64(max(begin-3, 0)), "Previous")}
	if begin+3 < total {draw_desktop_button(f, v, x0+78, y, 72, DESK_NEXT_ACCESS, u64(begin+3), "Next")}
	draw_desktop_button(f, v, x0+156, y, 86, DESK_DISMISS, d.preview_id, "Back")
	if app.desktop_launch_ready(app.hub_env(v.shell.model.hub).desktop) {
		button := "Authorize launch once" if review.choice.mode != .Instance_Reload else "Apply for future runs"
		draw_desktop_button(f, v, x0+248, y, 190, DESK_AUTHORIZE, d.preview_id, button)
	}
}

@(private)
review_lines :: proc(review: ^local.Review) -> int {
	return max(1, review.count) + (1 if review.definition.length > 0 else 0) +
		(1 + review.profiles * 5 if review.profiles > 0 else 0)
}

@(private)
review_line :: proc(review: ^local.Review, index: int, buf: []u8) -> (string, bool) {
	if index < review.count {
		node := &review.access[index]
		return fmt.bprintf(buf, "%s · %s (%s)", app.desktop_string(&node.id), aa.name(node.access.level),
			aa.source_name(node.access.source)), node.access.level == .Danger_Full_Access
	}
	if review.count == 0 && index == 0 {return "Compute only", false}
	i := index - max(1, review.count)
	if review.definition.length > 0 {return local.path_text(&review.definition), false}
	if i == 0 {return fmt.bprintf(buf, "Workspace %s", local.path_text(&review.workdir)), false}
	member := (i-1)/5
	model := &review.models[member]
	switch (i-1)%5 {
	case 0:
		return fmt.bprintf(buf, "%s · %s · %s", pv.driver_id(model.driver), pv.text_of(&model.instance),
			"default" if review.default_profile == model.profile else "alternate"), false
	case 1:
		spec, _ := ms.profile_spec(model.profile)
		medium := spec.effort == .Medium if review.profile_mode else review.legacy_effort_medium
		return fmt.bprintf(buf, "%s / %s · effort %s", pv.text_of(&model.vendor), pv.text_of(&model.model),
			"medium" if medium else "unset"), false
	case 2:
		return fmt.bprintf(buf, "Executable %s", local.path_text(&review.executables[member])), false
	case 3:
		return fmt.bprintf(buf, "Executable digest %x", review.grant_paths[1+2*member].digest), false
	case 4:
		return fmt.bprintf(buf, "Private home %s", local.path_text(&review.homes[member])), false
	}
	return "", false
}

@(private)
desktop_key :: proc(d: ^Desktop_Data, verb: u8, target: u64, revision: u64) -> app.Desktop_Key {
	return {stamp = d.stamp, section_generation = d.generation, verb = verb, target = target, expected_revision = revision}
}

@(private)
desktop_post :: proc(s: ^Screen_State, v: ^shell.View, key: app.Desktop_Key, input: []u8 = nil) -> bool {
	ticket, ok := app.hub_post_desktop(v.shell.model.hub, v.section, key, input = input)
	if !ok {return false}
	s.desktop.ticket, s.desktop.key = ticket, key
	s.note_n = copy(s.note[:], "Working…")
	return true
}

@(private)
desktop_current :: proc(s: ^Screen_State, v: ^shell.View, prior: app.Desktop_Key, preview: u64) -> bool {
	data, ok := data_of(v)
	return ok && desktop_visible(s, data) && shell.view_presented(v) && data.desktop.stamp == prior.stamp &&
		data.desktop.generation == prior.section_generation && data.desktop.preview_id == preview
}

@(private)
desktop_click :: proc(s: ^Screen_State, v: ^shell.View, data: ^Data, t: shell.Target) -> bool {
	if !shell.view_presented(v) || !desktop_visible(s, data) || s.desktop.ticket != 0 {return false}
	d := &data.desktop
	switch t.kind {
	case DESK_PREV_SESSION, DESK_NEXT_SESSION:
		if t.key == 0 || t.key > u64(d.count) {return false}
		s.desktop.selected = d.history[t.key-1].session
		return true
	case DESK_NEXT_ACCESS, DESK_PREV_ACCESS:
		if d.preview_id == 0 || t.key >= u64(review_lines(&d.review)) {return false}
		s.desktop.access_at = int(t.key)
		return true
	case DESK_OPEN, DESK_STOP:
		ref, ok := session_reference(d, t.key)
		if !ok || t.key != selected_ordinal(&s.desktop, d) {return false}
		verb := DESKTOP_OPEN_SESSION if t.kind == DESK_OPEN else DESKTOP_STOP_SESSION
		if t.kind == DESK_STOP && !x.active(d.history[t.key-1].phase) {return false}
		key := desktop_key(d, verb, t.key, ref.binding.revision)
		if t.kind == DESK_STOP {
			buf: [128]u8
			answer, accepted := shell.view_author_panel(v,
				{title = "Stop this session", message = fmt.bprintf(buf[:], "Request stop for session %d?", ref.session), accept = "Stop"},
				v.shell.allocator)
			delete(answer, v.shell.allocator)
			if !accepted || !desktop_current(s, v, key, 0) {return false}
			current, have := data_of(v)
			if !have || selected_ordinal(&s.desktop, &current.desktop) != key.target {return false}
		}
		return desktop_post(s, v, key)
	case DESK_AUTHORIZE, DESK_DISMISS:
		if t.key == 0 || d.preview_id != t.key {return false}
		if t.kind == DESK_AUTHORIZE && !app.desktop_launch_ready(app.hub_env(v.shell.model.hub).desktop) {return false}
		verb := DESKTOP_AUTHORIZE if t.kind == DESK_AUTHORIZE else DESKTOP_DISMISS
		key := desktop_key(d, verb, t.key, d.binding.revision)
		if verb == DESKTOP_AUTHORIZE && (d.review.profiles > 0 || d.review.choice.mode == .Instance_Concurrent) {
			if !review_instance_offer(s, v, key) {
				return desktop_post(s, v, desktop_key(d, DESKTOP_DISMISS, t.key, d.binding.revision))
			}
		}
		return desktop_post(s, v, key)
	case DESK_RUN, DESK_CONCURRENT, DESK_RELOAD, DESK_AGENT_RUN, DESK_AGENT_CONCURRENT:
		if d.preview_id != 0 || t.key != d.generation ||
		   !app.desktop_launch_ready(app.hub_env(v.shell.model.hub).desktop) {return false}
		return pick_desktop_input(s, v, d, t.kind)
	}
	return false
}

@(private)
confirm_desktop_launch :: proc(v: ^shell.View, d: ^Desktop_Data) -> bool {
	// Every path and access row remains readable in the scrollable panel.
	builder, err := strings.builder_make_len_cap(0, 32*1024, v.shell.allocator)
	if err != nil {return false}
	defer strings.builder_destroy(&builder)
	review := &d.review
	line: [1100]u8
	head := fmt.bprintf(line[:], "%s %s · row %d · session %d\nRevision %x\nPlan instance %x\n%d steps · %d ms\n",
		scope_title(ins.Scope(d.binding.scope)), app.desktop_string(&d.binding.identity), d.binding.revision,
		review.choice.next_session, review.selected.revision, review.selected.instance, review.steps, review.deadline_ms)
	strings.write_string(&builder, head)
	if review.choice.active_count > 0 {
		strings.write_string(&builder, "Other active sessions")
		for session in review.choice.active_sessions[:review.choice.active_count] {
			strings.write_string(&builder, fmt.bprintf(line[:], " %d", session))
		}
		strings.write_string(&builder, "\n")
	}
	full_access := false
	for i in 0 ..< review_lines(review) {
		text, full := review_line(review, i, line[:])
		full_access = full_access || full
		added, write_err := strings.write_string(&builder, text)
		if write_err != nil || added != len(text) {return false}
		strings.write_string(&builder, "\n")
	}
	message := "Review the exact session, routes, paths, and agent access."
	if full_access {message = "At least one agent node has full access. Review all routes and access levels before authorizing."}
	text := strings.to_string(builder)
	answer, accepted := shell.view_author_panel(v, {
		title = review_mode(review.choice.mode), message = message, accept = "Authorize launch once",
		text = text, limit = len(text),
	}, v.shell.allocator)
	delete(answer, v.shell.allocator)
	return accepted
}

@(private)
pick_desktop_input :: proc(s: ^Screen_State, v: ^shell.View, d: ^Desktop_Data, kind: u8) -> bool {
	verb := DESKTOP_PREVIEW_RUN
	if kind == DESK_CONCURRENT || kind == DESK_AGENT_CONCURRENT {verb = DESKTOP_PREVIEW_CONCURRENT}
	if kind == DESK_RELOAD {verb = DESKTOP_PREVIEW_RELOAD}
	key := desktop_key(d, verb, d.generation, d.binding.revision)
	a := v.shell.allocator
	bridge := s.desktop.ui
	if kind == DESK_RELOAD {
		if bridge.choose_definition == nil {return false}
		path, chosen := bridge.choose_definition(bridge.user, v, a)
		defer delete(path, a)
		if !chosen || !ins.path_ok(path) || !desktop_current(s, v, key, 0) {return false}
		buf: [1024]u8
		n := copy(buf[:], path)
		return desktop_post(s, v, key, buf[:n+1])
	}
	if kind == DESK_AGENT_RUN || kind == DESK_AGENT_CONCURRENT {
		if bridge.choose_grant == nil {return false}
		input, chosen := bridge.choose_grant(bridge.user, v, d.stamp, a)
		defer {
			if len(input) != 0 {mem.zero_explicit(raw_data(input), len(input))}
			delete(input, a)
		}
		if !chosen || len(input) == 0 || !desktop_current(s, v, key, 0) {return false}
		return desktop_post(s, v, key, input)
	}
	return desktop_post(s, v, key)
}

@(private)
desktop_outcome :: proc(s: ^Screen_State, v: ^shell.View, outcome: app.Outcome) -> bool {
	if s.desktop.ticket == 0 || outcome.ticket != s.desktop.ticket {return false}
	key := s.desktop.key
	s.desktop.ticket, s.desktop.key = 0, {}
	data, have := data_of(v)
	if outcome.desktop.key != key || !have || !desktop_visible(s, data) ||
	   data.desktop.generation != key.section_generation || data.desktop.stamp != key.stamp {
		s.note_n = 0
		return true
	}
	status := outcome.desktop.state
	note := "The request was refused. Review the selected definition and launch settings."
	#partial switch status {
	case .Pending: note = "Pending. Refresh the session or selection to confirm the result."
	case .Committed:
		note = ""
		if key.verb == DESKTOP_OPEN_SESSION && s.desktop.ui.open_timeline != nil {
			if !s.desktop.ui.open_timeline(s.desktop.ui.user, v, outcome.desktop.run) {note = "This session could not be opened."}
		}
	case .Requested: note = "Stop requested. The committed terminal result is still pending."
	case .Completed: note = "The request completed."
	case .Busy: note = "Instance is busy. Review the active sessions and try again."
	case .Stale: note = "The instance changed. Refresh and review again."
	case .Indeterminate: note = "Result indeterminate. Refresh the exact session before taking action."
	}
	if key.verb == DESKTOP_PREVIEW_RUN || key.verb == DESKTOP_PREVIEW_CONCURRENT || key.verb == DESKTOP_PREVIEW_RELOAD {
		s.desktop.access_at = 0
	}
	s.note_n = copy(s.note[:], note)
	return true
}

@(private)
review_instance_offer :: proc(state: rawptr, v: ^shell.View, key: app.Desktop_Key) -> bool {
	s := (^Screen_State)(state)
	data, ok := data_of(v)
	if !ok || s.desktop.ticket != 0 || !desktop_current(s, v, key, key.target) || key.verb != DESKTOP_AUTHORIZE ||
	   data.desktop.binding.revision != key.expected_revision ||
	   !app.desktop_launch_ready(app.hub_env(v.shell.model.hub).desktop) {return false}
	if confirm_desktop_launch(v, &data.desktop) && desktop_current(s, v, key, key.target) {return true}
	rt := app.hub_env(v.shell.model.hub).desktop
	if rt != nil {
		j := (^jobs.Jobs)(rt.jobs)
		offer := jobs.offer_snapshot(j, key.stamp)
		if offer.source == ID && offer.key == key {jobs.offer_invalidate(j, offer.serial, key)}
	}
	// The direct click posts its own dismissal. Settings supplies the same
	// review but otherwise has no way to retire the originating preview.
	if v.section != v.shell.active && s.desktop.ticket == 0 && desktop_current(s, v, key, key.target) {
		dismiss := key
		dismiss.verb = DESKTOP_DISMISS
		_ = desktop_post(s, v, dismiss)
	}
	return false
}

// Choice rows borrow the current immutable Source publication.
view_models :: proc(v: ^shell.View, stamp: app.Desktop_Stamp) -> []dl.Choice {
	data, ok := data_of(v)
	if !ok || data.desktop.stamp != stamp {return nil}
	return data.models
}
