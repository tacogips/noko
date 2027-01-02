#+build darwin
// Joining the three stores and grouping each topic's lines. Pure: no IO, every
// output in the given allocator. It runs on the worker, once for each changed
// snapshot, so that a build only reads what is visible.
package topics_screen

import "core:mem"
import "core:strings"
import "core:unicode/utf8"

import "./disclosure"
import delegate "../../delegate"
import tp "../../topics"
import wb "../../workboard"

Topic_In :: struct {
	revision: tp.Revision,
	directory: disclosure.Identity,
	policy: disclosure.File,
	id, title: string,
	life:      tp.Lifecycle,
	pinned:    bool,
}

Task_In :: struct {
	id:                   u64,
	public, topic, title: string,
	kind:                 wb.Kind,
	status:               wb.Status,
}

Agent_In :: struct {
	drone: disclosure.Drone,
	id, topic, reason, working_dir: string,
	agent:                          delegate.Agent,
	state:                          delegate.State,
	lost, cancelling:               bool,
	elapsed_ms:                     i64,
}

group_title :: proc "contextless" (g: Group) -> string {
	switch g {
	case .Working: return "Agents working"
	case .Proposed: return "Proposed"
	case .Backlog: return "Backlog"
	case .Todo: return "To do"
	case .In_Progress: return "In progress"
	case .Waiting_User: return "Waiting for you"
	case .Pending_Review: return "Waiting for review"
	case .Approved_For_Merge: return "Approved for merge"
	case .Verifying_Integration: return "Verifying"
	case .Blocked: return "Blocked"
	case .Done: return "Done"
	case .Cancelled: return "Cancelled"
	case .Finished: return "Finished agent tasks"
	}
	return ""
}

// The longest prefix of at most MAX_TITLE bytes that splits no character. The
// result borrows text.
cut_title :: proc "contextless" (text: string) -> string {
	if len(text) <= MAX_TITLE {return text}
	end := MAX_TITLE
	for end > 0 && !utf8.rune_start(text[end]) {end -= 1}
	return text[:end]
}

@(private = "file")
group_of_status :: proc "contextless" (s: wb.Status) -> Group {
	return Group(int(s) + 1)
}

@(private = "file")
Entry :: struct {
	revision: tp.Revision,
	directory: disclosure.Identity,
	policy: disclosure.File,
	id, title: string, // borrowed from the inputs
	life:      tp.Lifecycle,
	listed:    bool,
	pinned:    bool,
}

// The topics in the order they were first seen. Everything lives in scratch.
@(private = "file")
Index :: struct {
	at:      map[string]int,
	entries: [dynamic]Entry,
}

// The index of the topic of entry, adding it if it is new; -1 for a string that
// is no topic id. ok is false when memory ran out.
@(private = "file")
topic_of :: proc(x: ^Index, entry: Entry) -> (at: int, ok: bool) {
	if found, known := x.at[entry.id]; known {return found, true}
	if _, valid := wb.topic_make(entry.id); !valid {return -1, true}
	at = len(x.entries)
	if _, err := append(&x.entries, entry); err != nil {return -1, false}
	x.at[entry.id] = at
	// A map insertion without memory is silent.
	if entry.id not_in x.at {return -1, false}
	return at, true
}

// Preserve the list's collision behavior and report the earlier row so
// neither side of a collision can carry a disclosure capability.
@(private = "file")
unique_key :: proc(used: ^map[u64]int, text: string, row: int) -> (key: u64, collision: int, ok: bool) {
	key = key_of(text)
	if earlier, found := used^[key]; found {return 0, earlier, true}
	used^[key] = row
	return key, -1, key in used^
}

// Inputs are borrowed; every string in data is copied into a. False when memory
// ran out; data is then incomplete and must not be published.
assemble :: proc(
	data: ^Data,
	stored: []Topic_In,
	tasks: []Task_In,
	agents: []Agent_In,
	more: bool,
	a: mem.Allocator,
	scratch: mem.Allocator,
) -> bool {
	// The problems are the caller's.
	problems := data.problems
	data^ = {problems = problems, more_agents = more}

	index := Index{}
	index.at = make(map[string]int, allocator = scratch)
	entries, eerr := make([dynamic]Entry, scratch)
	if eerr != nil {return false}
	index.entries = entries

	task_topic, terr := make([]int, len(tasks), scratch)
	agent_topic, aerr := make([]int, len(agents), scratch)
	if terr != nil || aerr != nil {return false}

	// Store order, then topics only on the board, then only in agent tasks.
	for s in stored {
		if _, ok := topic_of(&index, {id = s.id, title = s.title, life = s.life, listed = true, pinned = s.pinned,
		                             revision = s.revision, directory = s.directory, policy = s.policy}); !ok {
			return false
		}
	}
	for t, i in tasks {
		at, ok := topic_of(&index, {id = t.topic})
		if !ok {return false}
		task_topic[i] = at
	}
	for g, i in agents {
		at, ok := topic_of(&index, {id = g.topic})
		if !ok {return false}
		agent_topic[i] = at
	}

	data.total_topics = len(index.entries)
	shown := min(len(index.entries), MAX_TOPIC_ROWS)
	rows, rerr := make([]Topic_Row, shown, a)
	if rerr != nil {return false}
	used_topics := make(map[u64]int, allocator = scratch)
	for i in 0 ..< shown {
		e := index.entries[i]
		id, ierr := strings.clone(e.id, a)
		if ierr != nil {return false}
		title := ""
		if e.title != "" {
			copied, cerr := strings.clone(e.title, a)
			if cerr != nil {return false}
			title = copied
		} else {
			title = id[len(wb.TOPIC_PREFIX):]
		}
		key, collision, ok := unique_key(&used_topics, e.id, i)
		if !ok {return false}
		if collision >= 0 {rows[collision].policy = {}}
		rows[i] = {id = id, title = title, key = key, listed = e.listed, life = e.life, pinned = e.pinned,
		           revision = e.revision, directory = e.directory, policy = e.policy}
	}
	data.topics = rows

	// The anchor of a topic is not a task.
	count := 0
	for t in tasks {
		if t.kind != .Topic {count += 1}
	}
	task_rows, kerr := make([]Task_Row, count, a)
	if kerr != nil {return false}
	j := 0
	for t, i in tasks {
		if t.kind == .Topic {continue}
		public, perr := strings.clone(t.public, a)
		title, cerr := strings.clone(cut_title(t.title), a)
		if perr != nil || cerr != nil {return false}
		at := task_topic[i]
		if at >= shown {at = -1}
		task_rows[j] = {id = t.id, public = public, title = title, topic = i32(at), kind = t.kind, status = t.status}
		j += 1
		if t.kind == .Task && t.status != .Done && t.status != .Cancelled {
			data.open += 1
			if at >= 0 {rows[at].open += 1}
		}
	}
	data.tasks = task_rows

	agent_rows, gerr := make([]Agent_Row, len(agents), a)
	if gerr != nil {return false}
	used_agents := make(map[u64]int, allocator = scratch)
	busy := 0
	for g, i in agents {
		id, ierr := strings.clone(g.id, a)
		reason, rrerr := strings.clone(g.reason, a)
		dir, derr := strings.clone(g.working_dir, a)
		if ierr != nil || rrerr != nil || derr != nil {return false}
		key, collision, ok := unique_key(&used_agents, g.id, i)
		if !ok {return false}
		if collision >= 0 {agent_rows[collision].drone = {}}
		at := agent_topic[i]
		if at >= shown {at = -1}
		agent_rows[i] = {
			drone       = g.drone,
			id          = id,
			key         = key,
			topic       = i32(at),
			agent       = g.agent,
			state       = g.state,
			lost        = g.lost,
			cancelling  = g.cancelling,
			reason      = reason,
			working_dir = dir,
			elapsed_ms  = g.elapsed_ms,
		}
		if working(&agent_rows[i]) {
			busy += 1
			if at >= 0 {rows[at].working += 1}
		}
	}
	data.agents = agent_rows

	active, werr := make([]i32, busy, a)
	if werr != nil {return false}
	n := 0
	for &row, i in agent_rows {
		if working(&row) {
			active[n] = i32(i)
			n += 1
		}
	}
	data.working = active
	// A menu entry must open something: an agent that can be selected, on a
	// topic that is shown and can be selected.
	for i in active {
		if data.menu_n == len(data.menu) {break}
		agent := &agent_rows[i]
		if agent.key == 0 || agent.topic < 0 || rows[agent.topic].key == 0 {continue}
		data.menu[data.menu_n] = i
		data.menu_n += 1
	}

	// Two passes and no sort: count, then fill in input order.
	counts, nerr := make([][Group]int, shown, scratch)
	cursors, cerr := make([][Group]int, shown, scratch)
	if nerr != nil || cerr != nil {return false}
	for &t in task_rows {
		if t.topic >= 0 {counts[t.topic][group_of_status(t.status)] += 1}
	}
	for &g in agent_rows {
		if g.topic >= 0 {counts[g.topic][.Working if working(&g) else .Finished] += 1}
	}
	for i in 0 ..< shown {
		size := 0
		for g in Group {
			if counts[i][g] > 0 {size += counts[i][g] + 1}
		}
		lines, lerr := make([]Line, size, a)
		if lerr != nil {return false}
		at := 0
		for g in Group {
			c := counts[i][g]
			if c == 0 {continue}
			value := c
			when MUTANT == "header_count" {
				value = c + 1
			}
			lines[at] = {kind = .Header, group = g, value = i32(value)}
			cursors[i][g] = at + 1
			at += c + 1
		}
		rows[i].lines = lines
	}
	for &t, k in task_rows {
		if t.topic < 0 {continue}
		g := group_of_status(t.status)
		rows[t.topic].lines[cursors[t.topic][g]] = {kind = .Task, group = g, value = i32(k)}
		cursors[t.topic][g] += 1
	}
	for &row, k in agent_rows {
		if row.topic < 0 {continue}
		g: Group = .Working if working(&row) else .Finished
		rows[row.topic].lines[cursors[row.topic][g]] = {kind = .Agent, group = g, value = i32(k)}
		cursors[row.topic][g] += 1
	}
	return true
}
