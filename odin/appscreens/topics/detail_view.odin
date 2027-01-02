#+build darwin
package topics_screen

import "core:sync"

import "./disclosure"
import appmodel "../../appmodel"
import appshell "../../appshell"
import jobs "../../topicjobs"
import ui "../../../vendor/emaki/odin/gekko/ui"

@(private)
Detail_Target :: enum u8 {
	Receipt = 32, Upkeep_History, Upkeep_Suggestions, Memory, Next, Back,
	Look_Around_History, Look_Around_Suggestions,
}

@(private)
Detail_State :: struct {
	want: disclosure.Request,
	accepted, failures: u64,
	list: appshell.List,
	note: string, // fixed diagnostic
}

@(private)
detail_host_of :: proc(v: ^appshell.View) -> ^Detail_Host {
	return (^Detail_Host)(appmodel.hub_env(v.shell.model.hub).topic_disclosure)
}

@(private)
detail_failures :: proc(v: ^appshell.View) -> u64 {
	return v.shell.model.health[v.section].failures
}

@(private)
detail_healthy :: proc(v: ^appshell.View) -> bool {
	return !v.shell.model.health[v.section].failed && appshell.view_problem(v) == ""
}

@(private)
detail_clear :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	old := s.disclosed
	s.disclosed = {}
	if old.want.ticket != 0 {
		if host := detail_host_of(v); host != nil {detail_revoke(host, old.want)}
	}
	return old.want.ticket != 0 || old.note != ""
}

@(private)
detail_refresh :: proc(state: rawptr, v: ^appshell.View) {
	_ = detail_clear((^Screen_State)(state), v)
}

@(private)
detail_back :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	key := s.disclosed.want.row
	if !detail_clear(s, v) {return false}
	if key != 0 {_, _ = appshell.view_post(v, u8(Detail_Verb.Back), key)}
	return true
}

@(private)
detail_open :: proc(s: ^Screen_State, v: ^appshell.View, request: disclosure.Request, verb: Detail_Verb) {
	if request.subject.tab == .None || !detail_healthy(v) {
		detail_clear(s, v)
		s.disclosed.note = DETAIL_UNAVAILABLE
		return
	}
	host := detail_host_of(v)
	old := s.disclosed.want
	s.disclosed = {}
	if host == nil {return}
	// Replace the old request under one lock. A worker between reads must see
	// either the prior page or its successor so it can still validate Next.
	// The worker can take the action immediately but cannot see a partial request.
	sync.mutex_lock(&host.mutex)
	defer sync.mutex_unlock(&host.mutex)
	if host.generation >= appshell.MAX_TARGET_KEY || detail_failures(v) == max(u64) ||
	   (verb == .Next && host.want != old) {
		if host.want == old {host.want = {}}
		s.disclosed.note = DETAIL_UNAVAILABLE
		return
	}
	ticket, posted := appshell.view_post(v, u8(verb), request.row)
	if !posted {
		if host.want == old {host.want = {}}
		s.disclosed.note = REFUSED_POST
		return
	}
	host.generation += 1
	want := request
	want.generation, want.ticket = host.generation, ticket
	host.want = want
	s.disclosed = {want = want, failures = detail_failures(v)}
}

@(private)
picked_agent :: proc(s: ^Screen_State, data: ^Data) -> ^Agent_Row {
	row, ok := selected_row(s, data)
	if !ok || s.picked.kind != .Agent || s.picked_line < 0 || s.picked_line >= len(row.lines) {return nil}
	line := row.lines[s.picked_line]
	if line.kind != .Agent {return nil}
	agent := &data.agents[line.value]
	return agent if agent.key == s.picked.key else nil
}

@(private)
detail_open_agent :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) {
	if detail_host_of(v) == nil {return}
	agent := picked_agent(s, data)
	subject := detail_subject(data, s.topic_index, agent, .Receipt, .Invalid)
	if subject.tab == .None {
		detail_clear(s, v)
		if agent != nil {s.disclosed.note = DETAIL_UNAVAILABLE}
		return
	}
	detail_open(s, v, {row = agent.key, subject = subject}, .Receipt)
}

@(private)
detail_selected :: proc(s: ^Screen_State, data: ^Data) -> disclosure.Subject {
	want := s.disclosed.want
	if want.subject.tab == .Receipt {
		agent := picked_agent(s, data)
		if agent == nil || agent.key != want.row {return {}}
		return detail_subject(data, s.topic_index, agent, .Receipt, .Invalid)
	}
	if s.topic != want.row {return {}}
	return detail_subject(data, s.topic_index, nil, want.subject.tab, want.subject.kind)
}

@(private)
visible_detail :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) -> ^Detail {
	d := &s.disclosed
	if d.want.ticket == 0 || data.detail.problem != "" {return nil}
	if !disclosure.visible(d.want, data.detail.request, detail_selected(s, data),
		d.accepted, appshell.view_acted(v), d.failures, detail_failures(v), detail_healthy(v)) {return nil}
	host := detail_host_of(v)
	if host == nil || detail_request(host) != d.want {return nil}
	return &data.detail
}

@(private)
detail_update :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) {
	want := s.disclosed.want
	if want.ticket == 0 {return}
	note := ""
	if !detail_healthy(v) || detail_failures(v) != s.disclosed.failures ||
	   detail_selected(s, data) != want.subject {
		note = DETAIL_UNAVAILABLE
	}
	if data.detail.request == want && data.detail.problem != "" {note = data.detail.problem}
	if note == "" {return}
	detail_clear(s, v)
	s.disclosed.note = note
	// A failed draft can leave old data held by the model. Demand a fresh
	// publication before reuse even when no part stamp has changed.
	appmodel.hub_refresh_source(v.shell.model.hub, ID)
}

@(private)
detail_outcome :: proc(s: ^Screen_State, v: ^appshell.View, outcome: appmodel.Outcome) -> bool {
	want := s.disclosed.want
	if want.ticket == 0 || outcome.ticket != want.ticket {return false}
	if outcome.code == DETAIL_OK && outcome.key == want.row {
		s.disclosed.accepted = want.ticket
	} else {
		detail_clear(s, v)
		s.disclosed.note = DETAIL_UNAVAILABLE
	}
	return true
}

@(private)
detail_click :: proc(s: ^Screen_State, v: ^appshell.View, t: appshell.Target) -> (bool, bool) {
	if t.kind < u8(Detail_Target.Receipt) || t.kind > u8(Detail_Target.Look_Around_Suggestions) {return false, false}
	if !appshell.view_presented(v) || armed(s) {return true, false}
	data, ok := data_of(v)
	if !ok {return true, false}
	kind := Detail_Target(t.kind)
	switch kind {
	case .Back:
		return true, t.key == s.disclosed.want.generation && detail_back(s, v)
	case .Next:
		d := visible_detail(s, v, data)
		if d == nil || d.next == {} || t.key != d.request.generation {return true, false}
		want := d.request
		detail_open(s, v, {row = want.row, subject = want.subject, cursor = d.next, previous = want.ticket}, .Next)
		return true, true
	case .Receipt:
		agent := picked_agent(s, data)
		if agent == nil || agent.key != t.key {return true, false}
		detail_open_agent(s, v, data)
		return true, true
	case .Upkeep_History, .Upkeep_Suggestions, .Look_Around_History, .Look_Around_Suggestions, .Memory:
		if t.key != s.topic {return true, false}
		tab := disclosure.Tab.History
		job := jobs.Kind.Upkeep
		if kind == .Upkeep_Suggestions || kind == .Look_Around_Suggestions {tab = .Suggestions}
		if kind == .Look_Around_History || kind == .Look_Around_Suggestions {job = .Look_Around}
		if kind == .Memory {tab, job = .Memory, .Invalid}
		subject := detail_subject(data, s.topic_index, nil, tab, job)
		verb := Detail_Verb(int(Detail_Verb.Receipt) + int(tab) - 1)
		detail_open(s, v, {row = t.key, subject = subject}, verb)
		return true, true
	}
	return true, false
}

@(private)
detail_tabs :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data, row: ^Topic_Row) -> bool {
	return v.area.width - TOPIC_WIDTH >= 340 && detail_healthy(v) &&
	       detail_subject(data, s.topic_index, nil, .Memory, .Invalid).tab != .None && row.key == s.topic
}

@(private)
topic_lines_area :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data, row: ^Topic_Row) -> ui.Rect {
	area := lines_area(v)
	reserve := f32(0)
	if detail_tabs(s, v, data, row) {reserve += 72}
	if s.disclosed.want.ticket != 0 || s.disclosed.note != "" {reserve += 34}
	area.top += reserve
	area.height = max(0, area.height - reserve)
	return area
}

@(private)
button_detail :: proc(v: ^appshell.View, f: ^appshell.Frame, place: ui.Rect, kind: Detail_Target, key: u64, label: string) {
	appshell.frame_button(f, place, {u8(kind), key}, label, 8, v.theme.subtle, v.theme.ink)
}

@(private)
draw_disclosure :: proc(s: ^Screen_State, v: ^appshell.View, f: ^appshell.Frame, data: ^Data, row: ^Topic_Row, list: ui.Rect) -> bool {
	area := lines_area(v)
	x, y := area.left + 24, area.top
	if detail_tabs(s, v, data, row) && appshell.frame_push_clip(f, area) {
		width := max(0, area.width - 48)
		cell := (width - 16) / 3
		button_detail(v, f, {x, y, cell, 30}, .Upkeep_History, row.key, "Upkeep history")
		button_detail(v, f, {x + cell + 8, y, cell, 30}, .Upkeep_Suggestions, row.key, "Upkeep suggestions")
		button_detail(v, f, {x, y + 34, cell, 30}, .Look_Around_History, row.key, "Look-around history")
		button_detail(v, f, {x + cell + 8, y + 34, cell, 30}, .Look_Around_Suggestions, row.key, "Look-around suggestions")
		button_detail(v, f, {x + 2*(cell + 8), y, cell, 30}, .Memory, row.key, "Memory")
		agent := picked_agent(s, data)
		if detail_subject(data, s.topic_index, agent, .Receipt, .Invalid).tab != .None {
			button_detail(v, f, {x + 2*(cell + 8), y + 34, cell, 30}, .Receipt, agent.key, "Receipt")
		} else {
			appshell.frame_label(f, "Select an agent for its receipt", .Small, x + 2*(cell + 8) + 4, y + 53, cell - 8, v.theme.ink_secondary)
		}
		appshell.frame_pop_clip(f)
		y += 72
	}
	want := s.disclosed.want
	if want.ticket == 0 {
		if s.disclosed.note != "" {
			appshell.frame_label(f, s.disclosed.note, .Body, x, y + 22, area.width - 48, v.theme.coral)
		}
		return false
	}
	page := visible_detail(s, v, data)
	if appshell.frame_push_clip(f, area) {
		button_detail(v, f, {x, y, 76, 30}, .Back, want.generation, "Back")
		if page != nil && page.next != {} && area.width >= 308 {
			button_detail(v, f, {area.left + area.width - 104, y, 80, 30}, .Next, want.generation, "Next")
		}
		label := "Reading detail…"
		if page != nil {
			switch want.subject.tab {
			case .Receipt: label = "Agent task receipt"
			case .Memory: label = "Topic memory"
			case .History: label = "Upkeep history" if want.subject.kind == .Upkeep else "Look-around history"
			case .Suggestions: label = "Upkeep suggestions" if want.subject.kind == .Upkeep else "Look-around suggestions"
			case .None:
			}
		}
		appshell.frame_label(f, label, .Strong, x + 90, y + 20, area.width - 220, v.theme.ink)
		appshell.frame_pop_clip(f)
	}
	if page != nil && appshell.frame_push_clip(f, list) {
		first, end := appshell.list_range(&s.disclosed.list, list, len(page.rows), LINE_ROW)
		for i in first..<end {
			line := &page.rows[i]
			rect := appshell.list_row(&s.disclosed.list, list, LINE_ROW, i)
			appshell.frame_label(f, line.text, .Strong if line.heading else .Body, x, rect.top + 21, list.width - 48, v.theme.ink)
		}
		appshell.frame_pop_clip(f)
	}
	return true
}
