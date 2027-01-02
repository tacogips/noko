#+test
package workboard

import "core:testing"

T :: proc(s: string) -> Topic_ID {
	t, _ := topic_make(s)
	return t
}

// Run a command at the current version and require that failures leave the
// image bit-for-bit unchanged.
step :: proc(t: ^testing.T, s: ^State, cmd: Command) -> Result {
	before := state_digest(s)
	r := apply(s, s.version, cmd)
	if r.reason != .None {testing.expect_value(t, state_digest(s), before)}
	return r
}

@(test)
topic_ids_are_bounded_and_canonical :: proc(t: ^testing.T) {
	_, ok := topic_make("topic:general-1")
	testing.expect(t, ok)
	for bad in ([]string{"", "topic:", "general", "topic:UP", "topic:a b", "topic:a_b", "Topic:a"}) {
		_, ok = topic_make(bad)
		testing.expect(t, !ok, bad)
	}
	slug := "topic:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	_, ok = topic_make(slug)
	testing.expect(t, ok)
	_, ok = topic_make("topic:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")
	testing.expect(t, !ok)
	testing.expect(t, !text_valid(""))
	testing.expect(t, !text_valid("  \t"))
	testing.expect(t, !text_valid("a\x00b"))
	testing.expect(t, !text_valid("\xff"))
	testing.expect(t, text_valid("ok"))
}

@(test)
missing_topic_read_creates_nothing :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	before := state_digest(&s)
	which, _ := topic_lookup(&s, T("topic:general"))
	testing.expect_value(t, which, Topic_Lookup.Missing_Topic)
	_, why := list(&s, T("topic:general"), nil)
	testing.expect_value(t, why, Reason.Missing_Topic)
	_, why = lanes(&s, T("topic:general"))
	testing.expect_value(t, why, Reason.Missing_Topic)
	testing.expect_value(t, state_digest(&s), before)
	r := step(t, &s, Register_Topic{T("topic:general")})
	testing.expect(t, r.reason == .None && r.changed)
	which, _ = topic_lookup(&s, T("topic:general"))
	testing.expect_value(t, which, Topic_Lookup.No_Anchor)
	_, why = lanes(&s, T("topic:general"))
	testing.expect_value(t, why, Reason.No_Anchor)
}

@(test)
create_registers_and_reuses_anchor :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	r := step(t, &s, Create{T("topic:general"), .Task, "alpha", 0})
	testing.expect_value(t, r.reason, Reason.None)
	testing.expect_value(t, r.task, Task_ID(2))
	testing.expect_value(t, len(s.tasks), 2)
	testing.expect_value(t, s.tasks[0].kind, Kind.Topic)
	testing.expect_value(t, s.tasks[0].status, Status.Backlog)
	testing.expect_value(t, s.tasks[1].revision, u64(0))
	r = step(t, &s, Create{T("topic:general"), .Task, "beta", 0})
	testing.expect_value(t, r.task, Task_ID(3))
	testing.expect_value(t, len(s.tasks), 3)
	testing.expect_value(t, s.tasks[2].locations[0].position, u64(1))
	rows, _ := list(&s, nil, nil)
	defer rows_release(&rows)
	testing.expect_value(t, len(rows.rows), 3)
	testing.expect_value(t, rows.rows[0].id, Task_ID(1))
}

@(test)
stale_version_wins_and_changes_nothing :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	step(t, &s, Create{T("topic:general"), .Task, "a", 0})
	before := state_digest(&s)
	r := apply(&s, 0, Set_Status{2, .Done, 99})
	testing.expect_value(t, r.reason, Reason.Stale_Version)
	r = apply(&s, 0, Register_Topic{T("topic:general")})
	testing.expect_value(t, r.reason, Reason.Stale_Version)
	testing.expect_value(t, state_digest(&s), before)
}

@(test)
cycle_through_secondary_edge_is_rejected :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	top := T("topic:general")
	step(t, &s, Create{top, .Folder, "a", 0}) // 2
	step(t, &s, Create{top, .Folder, "b", 0}) // 3
	step(t, &s, Create{top, .Folder, "c", 0}) // 4
	// b is a secondary child of a; c a primary child of b.
	testing.expect_value(t, step(t, &s, Locate{3, 2}).reason, Reason.None)
	testing.expect_value(t, step(t, &s, Move{4, 3}).reason, Reason.None)
	// a under c would close a loop through the secondary edge a->b.
	testing.expect_value(t, step(t, &s, Move{2, 4}).reason, Reason.Cycle)
	testing.expect_value(t, step(t, &s, Locate{2, 4}).reason, Reason.Cycle)
	testing.expect_value(t, step(t, &s, Move{2, 2}).reason, Reason.Invalid_Parent)
	testing.expect_value(t, step(t, &s, Move{2, 99}).reason, Reason.Invalid_Parent)
	step(t, &s, Create{T("topic:other"), .Task, "x", 0}) // 6
	testing.expect_value(t, step(t, &s, Move{2, 6}).reason, Reason.Invalid_Parent)
	testing.expect_value(t, step(t, &s, Move{1, 2}).reason, Reason.Invalid_Kind)
}

@(test)
location_cap_primary_and_unplace :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	top := T("topic:general")
	step(t, &s, Create{top, .Task, "item", 0}) // 2, location to anchor
	for i in 0 ..< 19 {
		p := step(t, &s, Create{top, .Folder, "p", 0}).task
		testing.expect_value(t, step(t, &s, Locate{2, p}).reason, Reason.None)
		_ = i
	}
	testing.expect_value(t, int(s.tasks[1].count), 20)
	extra := step(t, &s, Create{top, .Folder, "extra", 0}).task
	testing.expect_value(t, step(t, &s, Locate{2, extra}).reason, Reason.Location_Cap)
	// A duplicate succeeds unchanged even at capacity.
	v := s.version
	r := step(t, &s, Locate{2, 1})
	testing.expect(t, r.reason == .None && !r.changed && s.version == v)
	// Remove primary: least (position, parent) is elected.
	testing.expect_value(t, step(t, &s, Unlocate{2, 1}).reason, Reason.None)
	elected := primary_index(&s.tasks[1])
	testing.expect(t, elected >= 0)
	for i in 0 ..< int(s.tasks[1].count) {
		l := s.tasks[1].locations[i]
		e := s.tasks[1].locations[elected]
		testing.expect(t, e.position < l.position || e.position == l.position && e.parent <= l.parent)
	}
	testing.expect_value(t, step(t, &s, Unlocate{2, 1}).reason, Reason.Not_Located)
	// Move to none removes the primary; last removal leaves it globally visible.
	for s.tasks[1].count > 0 {
		testing.expect_value(t, step(t, &s, Move{2, 0}).reason, Reason.None)
	}
	rows, _ := list(&s, top, nil)
	defer rows_release(&rows)
	found := false
	for row in rows.rows {if row.id == 2 {found = true}}
	testing.expect(t, found)
}

@(test)
status_policy :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	top := T("topic:general")
	step(t, &s, Create{top, .Task, "a", 0})
	testing.expect_value(t, step(t, &s, Set_Status{2, .Done, 0}).reason, Reason.Illegal_Transition)
	testing.expect_value(t, step(t, &s, Set_Status{2, .In_Progress, 5}).reason, Reason.Stale_Revision)
	testing.expect_value(t, step(t, &s, Set_Status{2, .Pending_Review, 0}).reason, Reason.Illegal_Transition)
	testing.expect_value(t, step(t, &s, Set_Status{2, .In_Progress, 0}).reason, Reason.None)
	r := step(t, &s, Set_Status{2, .In_Progress, 1})
	testing.expect(t, r.reason == .None && r.revision == 2)
	testing.expect_value(t, step(t, &s, Set_Status{2, .Approved_For_Merge, 2}).reason, Reason.Illegal_Transition)
	testing.expect_value(t, step(t, &s, Set_Status{2, .Done, 2}).reason, Reason.None)
	testing.expect_value(t, step(t, &s, Set_Status{2, .Cancelled, 3}).reason, Reason.Illegal_Transition)
	s2, ok := status_parse("InProgress")
	testing.expect(t, ok && s2 == .In_Progress)
	s2, ok = status_parse("pending_review")
	testing.expect(t, ok && s2 == .Pending_Review)
}

@(test)
links_comments_and_single_promotion :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	top := T("topic:general")
	step(t, &s, Create{top, .Task, "a", 0}) // 2
	step(t, &s, Create{top, .Task, "b", 0}) // 3
	step(t, &s, Create{T("topic:other"), .Task, "z", 0}) // 5
	testing.expect_value(t, step(t, &s, Add_Link{top, 2, 2}).reason, Reason.Self_Link)
	testing.expect_value(t, step(t, &s, Add_Link{top, 2, 5}).reason, Reason.Scope_Mismatch)
	testing.expect_value(t, step(t, &s, Add_Link{top, 2, 3}).reason, Reason.None)
	testing.expect_value(t, step(t, &s, Add_Link{top, 2, 3}).reason, Reason.Duplicate_Link)
	testing.expect_value(t, step(t, &s, Add_Link{top, 3, 2}).reason, Reason.Link_Cycle)
	c := step(t, &s, Add_Comment{2, "subtask", 0})
	testing.expect_value(t, c.comment, Comment_ID(1))
	testing.expect_value(t, step(t, &s, Add_Comment{3, "reply", 1}).reason, Reason.Scope_Mismatch)
	testing.expect_value(t, step(t, &s, Add_Comment{2, "reply", 9}).reason, Reason.Missing_Comment)
	step(t, &s, Add_Comment{2, "reply", 1})
	tasks := len(s.tasks)
	testing.expect_value(t, step(t, &s, Promote{T("topic:other"), 2, 1}).reason, Reason.Scope_Mismatch)
	testing.expect_value(t, step(t, &s, Promote{top, 3, 1}).reason, Reason.Scope_Mismatch)
	testing.expect_value(t, len(s.tasks), tasks)
	p := step(t, &s, Promote{top, 2, 1})
	testing.expect_value(t, p.reason, Reason.None)
	testing.expect_value(t, s.comments[0].promoted, p.task)
	k := find_task(&s, p.task)
	testing.expect(t, k >= 0 && s.tasks[k].title == "subtask" && s.tasks[k].status == .Backlog)
	testing.expect_value(t, step(t, &s, Promote{top, 2, 1}).reason, Reason.Already_Promoted)
	// A reopened (done and reverted) item cannot promote again either.
	step(t, &s, Set_Status{p.task, .Blocked, 0})
	step(t, &s, Set_Status{p.task, .Todo, 1})
	testing.expect_value(t, step(t, &s, Promote{top, 2, 1}).reason, Reason.Already_Promoted)
	testing.expect_value(t, len(s.tasks), tasks + 1)
	d, why := detail(&s, 2)
	defer detail_release(&d)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, len(d.comments), 2)
	testing.expect_value(t, len(d.outgoing), 1)
	testing.expect_value(t, len(d.ancestors), 1)
}

@(test)
children_follow_placement_order :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	top := T("topic:general")
	step(t, &s, Create{top, .Task, "a", 0})
	step(t, &s, Create{top, .Task, "b", 0})
	step(t, &s, Create{top, .Task, "c", 0})
	kids, why := children(&s, 1)
	defer rows_release(&kids)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, len(kids.rows), 3)
	testing.expect_value(t, kids.rows[0].id, Task_ID(2))
	testing.expect_value(t, kids.rows[1].id, Task_ID(3))
	testing.expect_value(t, kids.rows[2].id, Task_ID(4))
}

@(test)
board_has_all_lanes_in_order :: proc(t: ^testing.T) {
	s := state_init()
	defer state_release(&s)
	top := T("topic:general")
	step(t, &s, Create{top, .Task, "a", 0})
	step(t, &s, Create{top, .Task, "b", 0})
	step(t, &s, Set_Status{3, .Todo, 0})
	b, why := board(&s, 1)
	defer rows_release(&b)
	testing.expect_value(t, why, Reason.None)
	testing.expect_value(t, len(b.rows), 2)
	testing.expect_value(t, b.rows[0].status, Status.Backlog)
	testing.expect_value(t, b.rows[1].status, Status.Todo)
	testing.expect_value(t, b.lane_counts[Status.Backlog], 1)
	testing.expect_value(t, status_names[Status.Pending_Review], "pending_review")
	testing.expect_value(t, len(Status), LANE_COUNT)
}

// Hand-built corrupt history as a decoded image would carry it.
corrupt_state :: proc() -> State {
	s := state_init()
	top := T("topic:general")
	append(&s.topics, top)
	add :: proc(board: ^State, id: Task_ID, kind: Kind, status: Status, title: string, parent: Task_ID, pos: u64) {
		tk := Task{id = id, topic = T("topic:general"), kind = kind, status = status, edit_version = u64(id)}
		tk.title = clone_text(title)
		if parent != 0 {
			tk.count = 1
			tk.locations[0] = Location{parent, pos, true}
		}
		append(&board.tasks, tk)
	}
	add(&s, 1, .Topic, .Backlog, "topic:general", 0, 0)
	// Reversed input: child (2) before parent (3). 2 -> 3 -> 1.
	add(&s, 2, .Task, .Blocked, "child", 3, 0)
	add(&s, 3, .Task, .Blocked, "parent", 1, 0)
	add(&s, 4, .Task, .Proposed, "orphan", 99, 0) // missing parent
	add(&s, 5, .Task, .Todo, "loop-a", 6, 0)
	add(&s, 6, .Task, .Todo, "loop-b", 5, 0)
	s.next_task = 7
	return s
}

clone_text :: proc(s: string) -> string {
	b := make([]u8, len(s))
	copy(b, s)
	return string(b)
}

@(test)
corrupt_hierarchy_reads_are_bounded_and_flagged :: proc(t: ^testing.T) {
	s := corrupt_state()
	defer state_release(&s)
	before := state_digest(&s)
	rows, why := lanes(&s, T("topic:general"))
	defer rows_release(&rows)
	testing.expect_value(t, why, Reason.None)
	ids := make([dynamic]Task_ID, context.temp_allocator)
	for r in rows.rows {append(&ids, r.id)}
	// Proposed orphan first, then the Todo cycle once each, then Blocked.
	testing.expect_value(t, len(rows.rows), 5)
	testing.expect_value(t, rows.rows[0].id, Task_ID(4))
	testing.expect(t, .Missing_Parent in rows.rows[0].anomalies)
	testing.expect_value(t, rows.rows[1].id, Task_ID(5))
	testing.expect_value(t, rows.rows[2].id, Task_ID(6))
	testing.expect_value(t, rows.rows[2].depth, 1)
	testing.expect(t, .Cycle in rows.rows[1].anomalies && .Cycle in rows.rows[2].anomalies)
	// Blocked: parent 3 is a root (its parent is the anchor, outside the lane); child indented.
	testing.expect_value(t, rows.rows[3].id, Task_ID(3))
	testing.expect_value(t, rows.rows[3].depth, 0)
	testing.expect_value(t, rows.rows[4].id, Task_ID(2))
	testing.expect_value(t, rows.rows[4].depth, 1)
	l, _ := list(&s, nil, nil)
	defer rows_release(&l)
	testing.expect_value(t, len(l.rows), 6)
	d, dw := detail(&s, 6)
	defer detail_release(&d)
	testing.expect_value(t, dw, Reason.None)
	testing.expect(t, .Cycle in d.row.anomalies)
	testing.expect(t, len(d.ancestors) <= len(s.tasks))
	// Edits are rejected on a corrupt graph and nothing changes.
	r := apply(&s, 0, Register_Topic{T("topic:more")})
	testing.expect_value(t, r.reason, Reason.Corrupt_Graph)
	testing.expect_value(t, state_digest(&s), before)
}
