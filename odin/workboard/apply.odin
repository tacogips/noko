package workboard

// Apply one command to a complete image. The expected store version is
// compared before anything else, including for no-op commands. Every
// reason other than None leaves `s` untouched: the whole command is
// validated and every allocation is reserved before the first mutation.
apply :: proc(s: ^State, expected_version: u64, cmd: Command) -> (r: Result) {
	r.version = s.version
	context.allocator = s.allocator
	when MUTANT != "stale_bypass" {
		if expected_version != s.version {
			r.reason = .Stale_Version
			return
		}
	}
	if s.version == max(u64) {
		r.reason = .Overflow
		return
	}
	if ok, why := graph_ok(s); !ok {
		r.reason = why != .None ? why : .Corrupt_Graph
		return
	}
	if generic_blocked(s, cmd) {
		r.reason = .Managed_Task
		return
	}
	switch c in cmd {
	case Register_Topic: do_register(s, c, &r)
	case Create: do_create(s, c, &r)
	case Retitle: do_retitle(s, c, &r)
	case Move: do_move(s, c, &r)
	case Locate: do_locate(s, c, &r)
	case Unlocate: do_unlocate(s, c, &r)
	case Set_Status: do_status(s, c, &r)
	case Add_Link: do_link(s, c, &r)
	case Add_Comment: do_comment(s, c, &r)
	case Promote: do_promote(s, c, &r)
	case Add_External: do_external(s, c, &r)
	case Remove_Link: do_unlink(s, c, &r)
	case Add_Dependency: do_depend(s, c, &r)
	case Remove_Dependency: do_undepend(s, c, &r)
	case Unblock: do_unblock(s, c, &r)
	case: r.reason = .Invalid
	}
	if r.reason == .None && r.changed {
		s.version += 1
		r.version = s.version
	}
	return
}

// Generic edits that change a managed task's revision, status or placement
// would bypass the signed table or invalidate a signed fence.
@(private)
generic_blocked :: proc(s: ^State, cmd: Command) -> bool {
	// A running local attempt guards its task the same way.
	if len(s.attempts) > 0 {
		id: Task_ID
		#partial switch c in cmd {
		case Retitle: id = c.id
		case Move: id = c.id
		case Locate: id = c.id
		case Unlocate: id = c.id
		case Set_Status: id = c.id
		case Unblock: id = c.id
		}
		if id != 0 && attempt_running(s, id) {return true}
	}
	if len(s.handover.tasks) == 0 {return false}
	#partial switch c in cmd {
	case Retitle: return is_managed(s, c.id)
	case Move: return is_managed(s, c.id)
	case Locate: return is_managed(s, c.id)
	case Unlocate: return is_managed(s, c.id)
	case Set_Status: return is_managed(s, c.id)
	case Unblock: return is_managed(s, c.id)
	}
	return false
}

@(private)
note :: proc(r: ^Result, id: Task_ID) {
	if int(r.edited_n) < len(r.edited) {
		r.edited[r.edited_n] = id
		r.edited_n += 1
	}
}

// Revision and edit version of an existing item.
@(private)
touch :: proc(s: ^State, idx: int, r: ^Result) {
	t := &s.tasks[idx]
	t.revision += 1
	t.edit_version = s.version + 1
	r.task = t.id
	r.revision = t.revision
	r.changed = true
	note(r, t.id)
}

@(private)
revision_open :: proc(s: ^State, idx: int) -> bool {
	return s.tasks[idx].revision != max(u64)
}

@(private)
do_register :: proc(s: ^State, c: Register_Topic, r: ^Result) {
	if !topic_valid(c.topic) {r.reason = .Invalid_Topic;return}
	if topic_registered(s, c.topic) {return}
	if len(s.topics) >= MAX_ROWS {r.reason = .Table_Full;return}
	if err := reserve(&s.topics, len(s.topics) + 1); err != .None {r.reason = .Out_Of_Memory;return}
	append(&s.topics, c.topic)
	r.changed = true
}

// Insert a new item with one location. Allocation is reserved by the caller.
@(private)
push_task :: proc(s: ^State, topic: Topic_ID, kind: Kind, title: string, parent: Task_ID, position: u64, r: ^Result) -> Task_ID {
	id := Task_ID(s.next_task)
	s.next_task += 1
	t := Task {
		id           = id,
		topic        = topic,
		kind         = kind,
		status       = .Backlog,
		edit_version = s.version + 1,
		title        = title,
	}
	if parent != 0 {
		t.count = 1
		t.locations[0] = Location{parent, position, true}
	}
	append(&s.tasks, t)
	note(r, id)
	return id
}

@(private)
do_create :: proc(s: ^State, c: Create, r: ^Result) {
	create_item(s, c, .Backlog, "", r)
}

// Shared creation. The initial lane belongs to the new item only. An empty
// anchor title names the anchor after its topic.
@(private)
create_item :: proc(s: ^State, c: Create, initial: Status, anchor_name: string, r: ^Result) {
	if !topic_valid(c.topic) {r.reason = .Invalid_Topic;return}
	if c.kind == .Topic {r.reason = .Invalid_Kind;return}
	if !text_valid(c.title) {r.reason = .Invalid_Text;return}
	registered := topic_registered(s, c.topic)
	anchor := anchor_of(s, c.topic)
	if c.parent != 0 {
		p := find_task(s, c.parent)
		if !registered {r.reason = .Missing_Topic;return}
		if p < 0 || s.tasks[p].topic != c.topic {r.reason = .Invalid_Parent;return}
	}
	new_rows := anchor < 0 ? 2 : 1
	if len(s.tasks) + new_rows > MAX_ROWS || (!registered && len(s.topics) >= MAX_ROWS) {
		r.reason = .Table_Full
		return
	}
	if s.next_task > max(u64) - 2 {r.reason = .Overflow;return}
	parent := c.parent
	if parent == 0 {
		if anchor >= 0 {parent = s.tasks[anchor].id} else {parent = Task_ID(s.next_task)}
	}
	position: u64
	if anchor >= 0 || c.parent != 0 {
		pos, ok := append_position(s, parent)
		if !ok {r.reason = .Overflow;return}
		position = pos
	}
	title, terr := clone_string(c.title, s.allocator)
	if terr != .None {r.reason = .Out_Of_Memory;return}
	anchor_title: string
	if anchor < 0 {
		t := c.topic
		a, aerr := clone_string(anchor_name != "" ? anchor_name : topic_string(&t), s.allocator)
		if aerr != .None {
			delete(title, s.allocator)
			r.reason = .Out_Of_Memory
			return
		}
		anchor_title = a
	}
	e1 := reserve(&s.tasks, len(s.tasks) + new_rows)
	e2 := reserve(&s.topics, len(s.topics) + 1)
	if e1 != .None || e2 != .None {
		delete(title, s.allocator)
		delete(anchor_title, s.allocator)
		r.reason = .Out_Of_Memory
		return
	}
	if !registered {append(&s.topics, c.topic)}
	if anchor < 0 {push_task(s, c.topic, .Topic, anchor_title, 0, 0, r)}
	id := push_task(s, c.topic, c.kind, title, parent, position, r)
	s.tasks[len(s.tasks) - 1].status = initial
	r.task = id
	r.revision = 0
	r.changed = true
}

@(private)
do_retitle :: proc(s: ^State, c: Retitle, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	if s.tasks[idx].kind == .Topic {r.reason = .Invalid_Kind;return}
	if !text_valid(c.title) {r.reason = .Invalid_Text;return}
	if s.tasks[idx].title == c.title {return}
	if !revision_open(s, idx) {r.reason = .Overflow;return}
	title, err := clone_string(c.title, s.allocator)
	if err != .None {r.reason = .Out_Of_Memory;return}
	delete(s.tasks[idx].title, s.allocator)
	s.tasks[idx].title = title
	touch(s, idx, r)
}

// Least (position, parent) becomes primary when none remains.
@(private)
elect :: proc(t: ^Task) {
	if t.count == 0 {return}
	best := 0
	for i in 1 ..< int(t.count) {
		a, b := t.locations[i], t.locations[best]
		less := a.position < b.position || a.position == b.position && a.parent < b.parent
		when MUTANT == "wrong_election" {
			less = !less
		}
		if less {best = i}
	}
	t.locations[best].primary = true
}

@(private)
remove_location :: proc(t: ^Task, at: int) {
	for i in at ..< int(t.count) - 1 {t.locations[i] = t.locations[i + 1]}
	t.count -= 1
	t.locations[t.count] = {}
}

@(private)
do_move :: proc(s: ^State, c: Move, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[idx]
	if t.kind == .Topic {r.reason = .Invalid_Kind;return}
	if c.parent == 0 {
		old := primary_index(t)
		if old < 0 {return}
		if !revision_open(s, idx) {r.reason = .Overflow;return}
		remove_location(t, old)
		elect(t)
		touch(s, idx, r)
		return
	}
	if why := check_parent(s, idx, c.parent); why != .None {r.reason = why;return}
	existing := location_index(t, c.parent)
	old := primary_index(t)
	if existing >= 0 && existing == old {return}
	if !revision_open(s, idx) {r.reason = .Overflow;return}
	if existing >= 0 {
		t.locations[existing].primary = true
		if old >= 0 {
			remove_location(t, old)
		}
	} else {
		pos, ok := append_position(s, c.parent)
		if !ok {r.reason = .Overflow;return}
		loc := Location{c.parent, pos, true}
		if old >= 0 {t.locations[old] = loc} else {
			t.locations[t.count] = loc
			t.count += 1
		}
	}
	touch(s, idx, r)
}

@(private)
do_locate :: proc(s: ^State, c: Locate, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[idx]
	if t.kind == .Topic {r.reason = .Invalid_Kind;return}
	if why := check_parent(s, idx, c.parent); why != .None {r.reason = why;return}
	if location_index(t, c.parent) >= 0 {return}
	if t.count >= MAX_LOCATIONS {r.reason = .Location_Cap;return}
	if !revision_open(s, idx) {r.reason = .Overflow;return}
	pos, ok := append_position(s, c.parent)
	if !ok {r.reason = .Overflow;return}
	t.locations[t.count] = Location{c.parent, pos, t.count == 0}
	t.count += 1
	touch(s, idx, r)
}

@(private)
do_unlocate :: proc(s: ^State, c: Unlocate, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[idx]
	at := location_index(t, c.parent)
	if at < 0 {r.reason = .Not_Located;return}
	if !revision_open(s, idx) {r.reason = .Overflow;return}
	was_primary := t.locations[at].primary
	remove_location(t, at)
	if was_primary {elect(t)}
	touch(s, idx, r)
}

@(private)
transition_allowed :: proc(from, to: Status) -> bool {
	#partial switch from {
	case .Backlog: return to == .Todo || to == .In_Progress || to == .Blocked || to == .Cancelled
	case .Todo: return to == .In_Progress || to == .Blocked || to == .Cancelled
	case .In_Progress: return to == .In_Progress || to == .Waiting_User || to == .Done || to == .Blocked || to == .Cancelled
	case .Waiting_User: return to == .In_Progress || to == .Blocked || to == .Cancelled
	case .Blocked: return to == .Todo || to == .Cancelled
	}
	return false
}

// Statuses that start or finish work need every prerequisite Done.
@(private)
gated_status :: proc(to: Status) -> bool {
	return to == .Todo || to == .In_Progress || to == .Done
}

@(private)
do_status :: proc(s: ^State, c: Set_Status, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[idx]
	if t.revision != c.expected_revision {r.reason = .Stale_Revision;return}
	if int(c.status) >= LANE_COUNT {r.reason = .Invalid_Status;return}
	if !transition_allowed(t.status, c.status) {r.reason = .Illegal_Transition;return}
	if gated_status(c.status) {
		if why := dependency_gate(s, c.id); why != .None {r.reason = why;return}
	}
	if !revision_open(s, idx) {r.reason = .Overflow;return}
	t.status = c.status
	touch(s, idx, r)
}

@(private)
do_link :: proc(s: ^State, c: Add_Link, r: ^Result) {
	if !topic_valid(c.topic) {r.reason = .Invalid_Topic;return}
	if !topic_registered(s, c.topic) {r.reason = .Missing_Topic;return}
	a, b := find_task(s, c.from), find_task(s, c.to)
	if a < 0 || b < 0 {r.reason = .Missing_Task;return}
	if c.from == c.to {r.reason = .Self_Link;return}
	if s.tasks[a].topic != c.topic || s.tasks[b].topic != c.topic {r.reason = .Scope_Mismatch;return}
	for l in s.links {
		if l.from == c.from && l.to == c.to {r.reason = .Duplicate_Link;return}
	}
	if len(s.links) >= MAX_ROWS {r.reason = .Table_Full;return}
	if s.next_link == max(u64) {r.reason = .Overflow;return}
	found, why := link_reaches(s, c.to, c.from)
	if why != .None {r.reason = why;return}
	if found {r.reason = .Link_Cycle;return}
	if err := reserve(&s.links, len(s.links) + 1); err != .None {r.reason = .Out_Of_Memory;return}
	id := Link_ID(s.next_link)
	s.next_link += 1
	append(&s.links, Link{id, c.from, c.to})
	r.link = id
	r.changed = true
}

@(private)
do_comment :: proc(s: ^State, c: Add_Comment, r: ^Result) {
	idx := find_task(s, c.task)
	if idx < 0 {r.reason = .Missing_Task;return}
	if !text_valid(c.body) {r.reason = .Invalid_Text;return}
	if c.reply != 0 {
		p := find_comment(s, c.reply)
		if p < 0 {r.reason = .Missing_Comment;return}
		if s.comments[p].task != c.task {r.reason = .Scope_Mismatch;return}
	}
	if len(s.comments) >= MAX_ROWS {r.reason = .Table_Full;return}
	if s.next_comment == max(u64) {r.reason = .Overflow;return}
	body, err := clone_string(c.body, s.allocator)
	if err != .None {r.reason = .Out_Of_Memory;return}
	if rerr := reserve(&s.comments, len(s.comments) + 1); rerr != .None {
		delete(body, s.allocator)
		r.reason = .Out_Of_Memory
		return
	}
	id := Comment_ID(s.next_comment)
	s.next_comment += 1
	append(&s.comments, Comment{id = id, task = c.task, reply = c.reply, body = body})
	r.comment = id
	r.changed = true
}

@(private)
do_promote :: proc(s: ^State, c: Promote, r: ^Result) {
	if !topic_valid(c.topic) {r.reason = .Invalid_Topic;return}
	ci := find_comment(s, c.comment)
	if ci < 0 {r.reason = .Missing_Comment;return}
	ti := find_task(s, c.task)
	if ti < 0 {r.reason = .Missing_Task;return}
	if s.comments[ci].task != c.task || s.tasks[ti].topic != c.topic {r.reason = .Scope_Mismatch;return}
	if s.comments[ci].promoted != 0 {r.reason = .Already_Promoted;return}
	if len(s.tasks) >= MAX_ROWS {r.reason = .Table_Full;return}
	if s.next_task > max(u64) - 1 {r.reason = .Overflow;return}
	pos, ok := append_position(s, c.task)
	if !ok {r.reason = .Overflow;return}
	title, err := clone_string(s.comments[ci].body, s.allocator)
	if err != .None {r.reason = .Out_Of_Memory;return}
	if rerr := reserve(&s.tasks, len(s.tasks) + 1); rerr != .None {
		delete(title, s.allocator)
		r.reason = .Out_Of_Memory
		return
	}
	id := push_task(s, c.topic, .Task, title, c.task, pos, r)
	when MUTANT != "lost_promotion" {
		s.comments[ci].promoted = id
	}
	r.task = id
	r.comment = c.comment
	r.changed = true
}
