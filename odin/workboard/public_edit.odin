// The public board edits. They differ from the operator edits of apply in
// three typed ways: a new item may start in a lane other than backlog,
// placement edits leave the item revision and edit order alone, and an
// ordinary status may move between any lanes that do not claim approval.
// Edge checks, election, insertion, comments and promotion are shared.
package workboard

Public_Create :: struct {
	topic:        Topic_ID,
	kind:         Kind,
	title:        string,
	parent:       Task_ID, // zero: under the anchor
	status:       Status,
	anchor_title: string, // title of an anchor this creation materializes
}
// parent zero removes the primary and elects a survivor.
Public_Move :: struct {
	id:     Task_ID,
	parent: Task_ID,
}
Public_Locate :: struct {
	id:     Task_ID,
	parent: Task_ID,
}
// parent zero names an unknown parent: the edge is absent.
Public_Unlocate :: struct {
	id:     Task_ID,
	parent: Task_ID,
}
Public_Status :: struct {
	id:                Task_ID,
	status:            Status,
	expected_revision: u64,
}

Public_Command :: union {
	Public_Create,
	Public_Move,
	Public_Locate,
	Public_Unlocate,
	Public_Status,
	Add_Comment,
	Promote,
}

// Lanes that record an approval can only be reached through the signed
// handover path, never through an ordinary request.
public_status_allowed :: proc(to: Status) -> bool {
	return to != .Approved_For_Merge && to != .Verifying_Integration
}

public_apply :: proc(s: ^State, cmd: Public_Command) -> (r: Result) {
	r.version = s.version
	context.allocator = s.allocator
	if s.version == max(u64) {
		r.reason = .Overflow
		return
	}
	if ok, why := graph_ok(s); !ok {
		r.reason = why != .None ? why : .Corrupt_Graph
		return
	}
	guard: Command
	#partial switch c in cmd {
	case Public_Move: guard = Move{id = c.id}
	case Public_Locate: guard = Locate{id = c.id}
	case Public_Unlocate: guard = Unlocate{id = c.id}
	case Public_Status: guard = Set_Status{id = c.id}
	}
	if guard != nil && generic_blocked(s, guard) {
		r.reason = .Managed_Task
		return
	}
	switch c in cmd {
	case Public_Create:
		if !public_status_allowed(c.status) {
			r.reason = .Illegal_Transition
			return
		}
		create_item(s, Create{topic = c.topic, kind = c.kind, title = c.title, parent = c.parent}, c.status, c.anchor_title, &r)
	case Public_Move: public_move(s, c, &r)
	case Public_Locate: public_locate(s, c, &r)
	case Public_Unlocate: public_unlocate(s, c, &r)
	case Public_Status: public_set_status(s, c, &r)
	case Add_Comment: do_comment(s, c, &r)
	case Promote: do_promote(s, c, &r)
	case: r.reason = .Invalid
	}
	if r.reason == .None && r.changed {
		s.version += 1
		r.version = s.version
	}
	return
}

// A placement edit changes neither the item revision nor its edit order.
@(private)
placed :: proc(s: ^State, idx: int, r: ^Result) {
	r.task = s.tasks[idx].id
	r.revision = s.tasks[idx].revision
	r.changed = true
	note(r, r.task)
}

@(private)
public_move :: proc(s: ^State, c: Public_Move, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[idx]
	if c.parent == 0 {
		old := primary_index(t)
		if old < 0 {return}
		remove_location(t, old)
		elect(t)
		placed(s, idx, r)
		return
	}
	if t.kind == .Topic {r.reason = .Invalid_Kind;return}
	if why := check_parent(s, idx, c.parent); why != .None {r.reason = why;return}
	before := t^
	existing := location_index(t, c.parent)
	old := primary_index(t)
	if existing >= 0 && existing != old {
		t.locations[existing].primary = true
		if old >= 0 {remove_location(t, old)}
	} else {
		// A move to the same primary removes it and appends it again.
		if old >= 0 {remove_location(t, old)}
		pos, ok := append_position(s, c.parent)
		if !ok {
			t^ = before
			r.reason = .Overflow
			return
		}
		t.locations[t.count] = Location{c.parent, pos, true}
		t.count += 1
	}
	placed(s, idx, r)
}

@(private)
public_locate :: proc(s: ^State, c: Public_Locate, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[idx]
	if t.kind == .Topic {r.reason = .Invalid_Kind;return}
	if why := check_parent(s, idx, c.parent); why != .None {r.reason = why;return}
	// A duplicate succeeds even at the location limit.
	if location_index(t, c.parent) >= 0 {return}
	if t.count >= MAX_LOCATIONS {r.reason = .Location_Cap;return}
	pos, ok := append_position(s, c.parent)
	if !ok {r.reason = .Overflow;return}
	t.locations[t.count] = Location{c.parent, pos, t.count == 0}
	t.count += 1
	placed(s, idx, r)
}

@(private)
public_unlocate :: proc(s: ^State, c: Public_Unlocate, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[idx]
	at := location_index(t, c.parent)
	if at < 0 {return}
	was_primary := t.locations[at].primary
	remove_location(t, at)
	if was_primary {elect(t)}
	placed(s, idx, r)
}

@(private)
public_set_status :: proc(s: ^State, c: Public_Status, r: ^Result) {
	idx := find_task(s, c.id)
	if idx < 0 {r.reason = .Missing_Task;return}
	t := &s.tasks[idx]
	if t.revision != c.expected_revision {r.reason = .Stale_Revision;return}
	if !public_status_allowed(c.status) {r.reason = .Illegal_Transition;return}
	if gated_status(c.status) {
		if why := dependency_gate(s, c.id); why != .None {r.reason = why;return}
	}
	if !revision_open(s, idx) {r.reason = .Overflow;return}
	t.status = c.status
	touch(s, idx, r)
}
