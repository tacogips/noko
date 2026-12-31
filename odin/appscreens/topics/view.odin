#+build darwin
// The screen on the main thread: selection, keys, the confirmed cancel and
// pause and resume. No IO. The selection is a key, never a row number (T9), and
// its row numbers are found again on each Data event, so that a build searches
// nothing. Drawing is in draw.odin.
package topics_screen

import "core:fmt"
import "core:mem"

import appshell "../../appshell"
import decide "../../appshell/decide"
import delegate "../../delegate"
import window "../../../vendor/emaki/odin/gekko/window"

@(private)
KIND_TOPIC :: u8(1)
@(private)
KIND_TASK :: u8(2)
@(private)
KIND_AGENT :: u8(3)
@(private)
KIND_PAUSE :: u8(4)
@(private)
KIND_CANCEL :: u8(5)
@(private)
KIND_KEEP :: u8(6)
@(private)
KIND_YES :: u8(7)
@(private)
KIND_RESUME :: u8(8)

Focus :: enum u8 {
	Topics,
	Lines,
}

Picked :: struct {
	kind: Line_Kind,
	key:  u64, // 0: none
}

@(private)
Screen_State :: struct {
	disclosed: Detail_State,
	topics, lines, work_list: appshell.List,
	work_stamp, work_row, work_prompt, work_drawn, work_shown, work_ticket: u64,
	work_feedback: Work_Feedback,
	focus:         Focus,
	topic:         u64, // key; 0 before the first data
	topic_index:   int, // -1 when absent; found again on each Data event
	picked:        Picked,
	picked_line:   int, // -1 when absent; found again on each Data event
	confirm:       decide.Confirm, // run is the agent's key
	prompt_drawn:  u64,
	edit_ticket:   u64, // 0: no edit on its way
	edit_pause:    bool,
	edit_topic:    u64, // key of the topic of that edit
	note:          [200]u8,
	note_n:        int,
	// Taken when the cancel is armed: the data may change while it is open.
	prompt:        [512]u8,
	prompt_n:      int,
	agent_id:      [64]u8,
	agent_id_n:    int,
	visits:        int, // rows examined to find or step to one, counted only in tests
	draws:         int, // rows read by a build, counted only in tests
}

@(private)
screen_create :: proc(a: mem.Allocator) -> (rawptr, bool) {
	s, err := new(Screen_State, a)
	if err != nil {return nil, false}
	s.topic_index, s.picked_line = -1, -1
	return s, true
}

@(private)
screen_destroy :: proc(state: rawptr, a: mem.Allocator) {
	free((^Screen_State)(state), a)
}

@(private)
data_of :: proc(v: ^appshell.View) -> (^Data, bool) {
	return appshell.view_data(v, ID, Data)
}

@(private)
armed :: proc(s: ^Screen_State) -> bool {
	return s.confirm.phase == .Armed || s.confirm.phase == .Ready
}

// True when the confirmation changed.
@(private)
step :: proc(s: ^Screen_State, e: decide.Confirm_Event) -> (changed: bool, send: bool) {
	next, out := decide.confirm_step(s.confirm, e)
	changed = next != s.confirm
	s.confirm = next
	return changed, out
}

@(private)
topic_by_key :: proc(data: ^Data, key: u64) -> (int, bool) {
	if key == 0 {return 0, false}
	for row, i in data.topics {
		if row.key == key {return i, true}
	}
	return 0, false
}

@(private)
agent_by_key :: proc(data: ^Data, key: u64) -> (int, bool) {
	if key == 0 {return 0, false}
	for row, i in data.agents {
		if row.key == key {return i, true}
	}
	return 0, false
}

@(private)
selected_row :: proc(s: ^Screen_State, data: ^Data) -> (^Topic_Row, bool) {
	if s.topic_index < 0 || s.topic_index >= len(data.topics) {return nil, false}
	return &data.topics[s.topic_index], true
}

// The key of a line, 0 for a header and for one that cannot be selected.
@(private)
line_key :: proc(data: ^Data, line: Line) -> u64 {
	switch line.kind {
	case .Header:
		return 0
	case .Task:
		id := data.tasks[line.value].id
		return id if id <= appshell.MAX_TARGET_KEY else 0
	case .Agent:
		return data.agents[line.value].key
	}
	return 0
}

@(private)
find_picked :: proc(s: ^Screen_State, data: ^Data) {
	s.picked_line = -1
	row, ok := selected_row(s, data)
	if !ok || s.picked.key == 0 {return}
	for line, i in row.lines {
		when ODIN_TEST {s.visits += 1}
		if line.kind == s.picked.kind && line_key(data, line) == s.picked.key {
			s.picked_line = i
			return
		}
	}
}

// Finds the rows of the selection again. A selected topic that is gone is
// replaced by the first that can be selected.
@(private)
resolve :: proc(s: ^Screen_State, data: ^Data) {
	if i, found := topic_by_key(data, s.topic); found {
		s.topic_index = i
	} else {
		s.topic_index = -1
		key := u64(0)
		for row, n in data.topics {
			if row.key != 0 {
				key, s.topic_index = row.key, n
				break
			}
		}
		if key != s.topic {
			s.topic = key
			s.picked = {}
			s.lines = {}
			s.note_n = 0
			step(s, {kind = .Back})
		}
	}
	find_picked(s, data)
}

// Selecting another topic clears the picked line and withdraws the prompt.
@(private)
select_topic :: proc(s: ^Screen_State, data: ^Data, index: int) -> bool {
	key := data.topics[index].key
	if key == 0 || key == s.topic {return false}
	s.topic, s.topic_index = key, index
	s.picked, s.picked_line = {}, -1
	s.lines = {}
	s.note_n = 0
	step(s, {kind = .Back})
	return true
}

// at is the line of picked when the caller already stands on it, else -1 and
// the line is searched.
@(private)
select_line :: proc(s: ^Screen_State, data: ^Data, picked: Picked, at := -1) -> bool {
	if picked == s.picked {return false}
	s.picked = picked
	s.note_n = 0
	step(s, {kind = .Back})
	if at >= 0 {
		s.picked_line = at
	} else {
		find_picked(s, data)
	}
	return true
}

@(private)
say :: proc(s: ^Screen_State, text: string) {
	s.note_n = copy(s.note[:], text)
}

// The words of the question around the agent, the topic and the ID.
@(private)
CANCEL_FIXED :: "Cancel the  task of  (agent )?"

@(private)
REFUSED_POST :: "Too many requests are waiting. Try again."

// The agent on the picked line of the selected topic, when it can be cancelled.
// It is found by the index of that line, never by a scan of all agents.
@(private)
cancel_target :: proc(s: ^Screen_State, data: ^Data, key: u64) -> (^Agent_Row, bool) {
	if s.picked.kind != .Agent || s.picked.key != key {return nil, false}
	row, selected := selected_row(s, data)
	if !selected || row.key != s.topic || s.picked_line < 0 || s.picked_line >= len(row.lines) {return nil, false}
	line := row.lines[s.picked_line]
	if line.kind != .Agent {return nil, false}
	agent := &data.agents[line.value]
	if agent.key != key || int(agent.topic) != s.topic_index || !can_cancel(agent) {return nil, false}
	return agent, true
}

// The latest data still shows, in the selected topic, the task the question names.
@(private)
still_asked :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	agent, found := cancel_target(s, data, s.confirm.run)
	return found && agent.id == string(s.agent_id[:s.agent_id_n])
}

@(private)
confirm_yes :: proc(s: ^Screen_State, v: ^appshell.View) -> bool {
	// Only the prompt that is on screen now may be answered.
	if s.prompt_drawn != s.confirm.run || !appshell.view_presented(v) {return false}
	run := s.confirm.run
	changed, send := step(s, {kind = .Confirm, live = still_asked(s, v)})
	if send {
		ticket, ok := appshell.view_post(v, VERB_CANCEL, run)
		if ok {
			step(s, {kind = .Posted, ticket = ticket})
		} else {
			step(s, {kind = .Refused})
			say(s, REFUSED_POST)
		}
	}
	return changed
}

@(private)
arm :: proc(s: ^Screen_State, v: ^appshell.View, key: u64) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	agent, eligible := cancel_target(s, data, key)
	if !eligible {return false}
	title := data.topics[agent.topic].title
	// Nothing is asked about a task that cannot be named whole.
	name := delegate.agent_name(agent.agent)
	if len(agent.id) > len(s.agent_id) || len(CANCEL_FIXED) + len(name) + len(title) + len(agent.id) > len(s.prompt) {
		say(s, "This task cannot be named in full, so it cannot be cancelled here.")
		return true
	}
	changed, _ := step(s, {kind = .Arm, run = key, live = true})
	if !changed {return false}
	text := fmt.bprintf(s.prompt[:], "Cancel the %s task of %s (agent %s)?", name, title, agent.id)
	s.prompt_n = len(text)
	s.agent_id_n = copy(s.agent_id[:], agent.id)
	s.note_n = 0
	return true
}

// The current row determines which explicit action may be requested.
@(private)
edit_verb :: proc(row: ^Topic_Row) -> u8 {
	if !row.listed || row.key == 0 {return 0}
	switch row.life {
	case .Active: return VERB_PAUSE
	case .Paused, .Snoozed: return VERB_RESUME
	case .Settled, .Archived: return 0
	}
	return 0
}

// Pause or resume, one edit at a time. No confirmation: the same button undoes it.
@(private)
edit :: proc(s: ^Screen_State, v: ^appshell.View, key: u64, verb: u8) -> bool {
	data, ok := data_of(v)
	if !ok || key == 0 || key != s.topic || s.edit_ticket != 0 || !appshell.view_presented(v) {return false}
	row, selected := selected_row(s, data)
	if !selected || row.key != key || edit_verb(row) != verb {return false}
	detail_clear(s, v)
	ticket, posted := appshell.view_post(v, verb, key)
	if !posted {
		say(s, REFUSED_POST)
		return true
	}
	s.edit_ticket, s.edit_pause, s.edit_topic = ticket, verb == VERB_PAUSE, key
	s.note_n = 0
	return true
}

@(private)
clicked :: proc(s: ^Screen_State, v: ^appshell.View, t: appshell.Target) -> bool {
	data, ok := data_of(v)
	switch t.kind {
	case KIND_TOPIC:
		if !ok {return false}
		s.focus = .Topics
		if i, found := topic_by_key(data, t.key); found {
			if select_topic(s, data, i) {detail_clear(s, v)}
		}
		return true
	case KIND_TASK, KIND_AGENT:
		// A line of a frame that is to be drawn again may be of another topic.
		if !ok || !appshell.view_presented(v) {return false}
		s.focus = .Lines
		kind: Line_Kind = .Task if t.kind == KIND_TASK else .Agent
		changed := select_line(s, data, {kind, t.key})
		if kind == .Agent {
			detail_open_agent(s, v, data)
		} else if changed {detail_clear(s, v)}
		return true
	case KIND_PAUSE:
		return edit(s, v, t.key, VERB_PAUSE)
	case KIND_RESUME:
		return edit(s, v, t.key, VERB_RESUME)
	case KIND_CANCEL:
		return appshell.view_presented(v) && arm(s, v, t.key)
	case KIND_KEEP:
		changed, _ := step(s, {kind = .Back})
		return changed
	case KIND_YES:
		if t.key != s.confirm.run {return false}
		return confirm_yes(s, v)
	}
	return false
}

@(private)
reveal_line :: proc(s: ^Screen_State, v: ^appshell.View, data: ^Data) -> bool {
	row, ok := selected_row(s, data)
	if !ok || s.picked_line < 0 {return false}
	return appshell.list_reveal(&s.lines, topic_lines_area(s, v, data, row), len(row.lines), LINE_ROW, s.picked_line)
}

// Up and Down in the focused list. Headers and rows without a key are passed
// over; when none is left in that direction the selection stays.
@(private)
move :: proc(s: ^Screen_State, v: ^appshell.View, key: u16, modified: bool) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	row, has_row := selected_row(s, data)
	topics := s.focus == .Topics
	if !topics && !has_row {return false}
	count := len(data.topics) if topics else len(row.lines)
	current: Maybe(int)
	at := s.topic_index if topics else s.picked_line
	if at >= 0 {current = at}
	next, moved := appshell.list_step(current, count, key, modified)
	if !moved {return false}
	for {
		when ODIN_TEST {s.visits += 1}
		selectable := data.topics[next].key != 0 if topics else line_key(data, row.lines[next]) != 0
		if selectable {break}
		further, stepped := appshell.list_step(next, count, key, modified)
		if !stepped || further == next {
			// Nothing left in that direction: the selection stays, in view.
			if !topics {return reveal_line(s, v, data)}
			return at >= 0 && appshell.list_reveal(&s.topics, topic_area(v), len(data.topics), TOPIC_ROW, at)
		}
		next = further
	}
	if topics {
		changed := select_topic(s, data, next)
		if changed {detail_clear(s, v)}
		revealed := appshell.list_reveal(&s.topics, topic_area(v), len(data.topics), TOPIC_ROW, next)
		return changed || revealed
	}
	line := row.lines[next]
	changed := select_line(s, data, {line.kind, line_key(data, line)}, next)
	if changed {
		if line.kind == .Agent {detail_open_agent(s, v, data)} else {detail_clear(s, v)}
	}
	when MUTANT == "rescan" {find_picked(s, data)}
	revealed := reveal_line(s, v, data)
	return changed || revealed
}

@(private)
key_down :: proc(s: ^Screen_State, v: ^appshell.View, e: appshell.Event) -> bool {
	switch e.key {
	case window.KEY_UP, window.KEY_DOWN:
		// Arrow keys carry the Function and Numeric_Pad flags.
		modified := e.modifiers & {.Shift, .Control, .Option, .Command} != {}
		return move(s, v, e.key, modified)
	case window.KEY_TAB:
		s.focus = .Lines if s.focus == .Topics else .Topics
		return true
	case window.KEY_ESCAPE:
		if !armed(s) && detail_back(s, v) {return true}
		changed, _ := step(s, {kind = .Back})
		return changed
	case window.KEY_RETURN, window.KEY_KEYPAD_ENTER:
		if e.repeat || s.confirm.phase != .Ready {return false}
		return confirm_yes(s, v)
	}
	return false
}

@(private)
edit_note :: proc(code: u8, pause: bool) -> string {
	switch code {
	case u8(Act_Code.Done): return "The topic is paused." if pause else "The topic is active."
	case u8(Act_Code.Done_Unclosed):
		if pause {return "The topic is paused, but its folder could not be closed."}
		return "The topic is active, but its folder could not be closed."
	case u8(Act_Code.Gone): return "This topic is no longer there."
	case u8(Act_Code.Busy): return "The topics are in use. Try again."
	case u8(Act_Code.Refused): return "The topic cannot be changed in its present state."
	case u8(Act_Code.Not_Due): return "This topic is snoozed. It can be resumed later."
	}
	return "The change could not be confirmed. Check the topic before trying again."
}

@(private)
cancel_note :: proc(s: ^Screen_State, code: u8) {
	switch code {
	case u8(Act_Code.Done): say(s, "The task has ended.")
	case u8(Act_Code.Done_Unclosed): say(s, "The task has ended, but its folder could not be closed.")
	case u8(Act_Code.Requested_Unclosed): say(s, "Cancel requested, but the task folder could not be closed.")
	case u8(Act_Code.Requested): say(s, "Cancel requested. The agent is being stopped.")
	case u8(Act_Code.Gone): say(s, "This task is no longer there.")
	case u8(Act_Code.Busy): say(s, "The agent tasks are in use. Try again.")
	case:
		text := fmt.bprintf(
			s.note[:],
			"The task could not be cancelled. See: noko drone status %s",
			string(s.agent_id[:s.agent_id_n]),
		)
		s.note_n = len(text)
	}
}

// Selects the topic and the agent of an entry chosen in the status menu.
@(private)
open_agent :: proc(s: ^Screen_State, v: ^appshell.View, key: u64) -> bool {
	data, ok := data_of(v)
	if !ok {return false}
	i, found := agent_by_key(data, key)
	if !found {return false}
	topic := int(data.agents[i].topic)
	if topic < 0 || data.topics[topic].key == 0 {return false}
	if select_topic(s, data, topic) {detail_clear(s, v)}
	s.focus = .Lines
	select_line(s, data, {.Agent, key})
	appshell.list_reveal(&s.topics, topic_area(v), len(data.topics), TOPIC_ROW, topic)
	reveal_line(s, v, data)
	detail_open_agent(s, v, data)
	return true
}

@(private)
screen_event :: proc(state: rawptr, v: ^appshell.View, e: appshell.Event) -> bool {
	s := (^Screen_State)(state)
	cleared := false
	if e.kind == .Click && e.target.kind == u8(Work_Target.Open) {
		cleared = detail_clear(s, v)
	}
	work_handled, work_redraw := work_event(s, v, e)
	if work_handled {return work_redraw || cleared}
	switch e.kind {
	case .Click:
		if handled, redraw := detail_click(s, v, e.target); handled {return redraw}
		return clicked(s, v, e.target)
	case .Scroll:
		data, ok := data_of(v)
		if !ok {return false}
		if appshell.list_scroll(&s.topics, topic_area(v), len(data.topics), TOPIC_ROW, e) {return true}
		row, selected := selected_row(s, data)
		if !selected {return false}
		list := topic_lines_area(s, v, data, row)
		if s.disclosed.want.ticket != 0 {
			if detail := visible_detail(s, v, data); detail != nil {
				return appshell.list_scroll(&s.disclosed.list, list, len(detail.rows), LINE_ROW, e)
			}
			return false
		}
		return appshell.list_scroll(&s.lines, list, len(row.lines), LINE_ROW, e)
	case .Key:
		return key_down(s, v, e)
	case .Data:
		if data, ok := data_of(v); ok {resolve(s, data); detail_update(s, v, data)}
		if armed(s) && !still_asked(s, v) {step(s, {kind = .Data})}
		return true
	case .Outcome:
		if detail_outcome(s, v, e.outcome) {return true}
		if s.edit_ticket != 0 && e.outcome.ticket == s.edit_ticket {
			s.edit_ticket = 0
			// A result describes only the topic it was asked about.
			if s.topic == s.edit_topic {say(s, edit_note(e.outcome.code, s.edit_pause))}
			return true
		}
		subject := s.confirm.run
		changed, _ := step(s, {kind = .Outcome, ticket = e.outcome.ticket})
		if changed && s.picked == (Picked{.Agent, subject}) {cancel_note(s, e.outcome.code)}
		return true
	case .Shown:
		// Changes nothing that is drawn, so it asks for no rebuild.
		if s.prompt_drawn != 0 {step(s, {kind = .Shown, run = s.prompt_drawn})}
		return work_redraw
	case .Hidden:
		hidden := detail_clear(s, v)
		changed, _ := step(s, {kind = .Back})
		return changed || hidden || work_redraw
	case .Open_Key:
		return open_agent(s, v, e.open)
	}
	return false
}

// Runs after a publication. It reads the few agents that assemble chose and the
// count of the working ones, whose number is the badge also for those the menu
// cannot show. Without data nothing is counted yet, so the badge is partial.
@(private)
screen_menu :: proc(state: rawptr, v: ^appshell.View, m: ^appshell.Menu) {
	data, ok := data_of(v)
	if !ok {
		m.partial = true
		return
	}
	m.badge += len(data.working)
	if .Agents not_in data.known {m.partial = true}
	text: [200]u8
	for i in data.menu[:data.menu_n] {
		agent := &data.agents[i]
		topic := data.topics[agent.topic].title
		line := fmt.bprintf(
			text[:],
			"%s  %s  %s",
			delegate.agent_name(agent.agent),
			topic,
			delegate.state_name(agent.state),
		)
		if !appshell.menu_add(m, line, agent.key) {break}
	}
}
