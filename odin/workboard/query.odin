package workboard

import "core:slice"

// Reads never mutate the state and never create anything. Rows borrow titles
// from the state; the caller allocator owns the row and detail slices.

Rows :: struct {
	allocator:   mem_allocator,
	version:     u64,
	rows:        []Row,
	lane_counts: [LANE_COUNT]int,
}

Detail :: struct {
	allocator:  mem_allocator,
	version:    u64,
	row:        Row,
	placements: []Location,
	ancestors:  []Task_ID, // nearest first, bounded by the task count
	comments:   []Comment, // creation order; strings borrow from the state
	incoming:   []Link,
	outgoing:   []Link,
}

rows_release :: proc(r: ^Rows) {
	delete(r.rows, r.allocator)
	r^ = {}
}

detail_release :: proc(d: ^Detail) {
	delete(d.placements, d.allocator)
	delete(d.ancestors, d.allocator)
	delete(d.comments, d.allocator)
	delete(d.incoming, d.allocator)
	delete(d.outgoing, d.allocator)
	d^ = {}
}

// A missing topic and a registered topic without an anchor are different
// answers; neither creates anything.
topic_lookup :: proc(s: ^State, topic: Topic_ID) -> (Topic_Lookup, Task_ID) {
	if !topic_valid(topic) || !topic_registered(s, topic) {return .Missing_Topic, 0}
	a := anchor_of(s, topic)
	if a < 0 {return .No_Anchor, 0}
	return .Anchored, s.tasks[a].id
}

@(private)
make_row :: proc(t: ^Task, an: Anomalies, depth: int, position: u64) -> Row {
	return Row{id = t.id, topic = t.topic, kind = t.kind, status = t.status, revision = t.revision, depth = depth, position = position, anomalies = an, title = t.title}
}

// All items in identifier order, anchors included, optionally filtered.
list :: proc(s: ^State, topic: Maybe(Topic_ID), status: Maybe(Status), allocator := context.allocator) -> (out: Rows, reason: Reason) {
	if t, ok := topic.?; ok {
		if !topic_valid(t) {return {}, .Invalid_Topic}
		if !topic_registered(s, t) {return {}, .Missing_Topic}
	}
	an, aok := make([]Anomalies, len(s.tasks), allocator)
	if aok != .None {return {}, .Out_Of_Memory}
	defer delete(an, allocator)
	ctx := s^
	ctx.allocator = allocator
	parents, why := analyze(&ctx, an)
	if why != .None {return {}, why}
	delete(parents, allocator)
	rows, rerr := make([dynamic]Row, 0, len(s.tasks), allocator)
	if rerr != .None {return {}, .Out_Of_Memory}
	for &t, i in s.tasks {
		if tp, ok := topic.?; ok && t.topic != tp {continue}
		if st, ok := status.?; ok && t.status != st {continue}
		pos: u64
		if p := primary_index(&t); p >= 0 {pos = t.locations[p].position}
		append(&rows, make_row(&t, an[i], 0, pos))
	}
	out = Rows{allocator = allocator, version = s.version, rows = rows[:]}
	for r in out.rows {out.lane_counts[r.status] += 1}
	return out, .None
}

Child :: struct {
	idx:  int,
	pos:  u64,
	edit: u64,
	id:   Task_ID,
}

// Position, then newest edit first, then identifier.
@(private)
child_less :: proc(a, b: Child) -> bool {
	when MUTANT == "reverse_order" {
		if a.pos != b.pos {return a.pos > b.pos}
	} else {
		if a.pos != b.pos {return a.pos < b.pos}
	}
	if a.edit != b.edit {return a.edit > b.edit}
	return a.id < b.id
}

@(private)
children_of :: proc(s: ^State, parent: Task_ID, allocator: mem_allocator) -> (out: []Child, ok: bool) {
	list_, err := make([dynamic]Child, 0, 8, allocator)
	if err != .None {return nil, false}
	for &t, i in s.tasks {
		if at := location_index(&t, parent); at >= 0 {
			if _, aerr := append(&list_, Child{i, t.locations[at].position, t.edit_version, t.id}); aerr != .None {
				delete(list_)
				return nil, false
			}
		}
	}
	slice.sort_by(list_[:], child_less)
	return list_[:], true
}

// Direct children, secondary placements included once, in placement order.
children :: proc(s: ^State, parent: Task_ID, allocator := context.allocator) -> (out: Rows, reason: Reason) {
	if find_task(s, parent) < 0 {return {}, .Missing_Task}
	kids, ok := children_of(s, parent, allocator)
	if !ok {return {}, .Out_Of_Memory}
	defer delete(kids, allocator)
	an, aok := make([]Anomalies, len(s.tasks), allocator)
	if aok != .None {return {}, .Out_Of_Memory}
	defer delete(an, allocator)
	ctx := s^
	ctx.allocator = allocator
	parents, why := analyze(&ctx, an)
	if why != .None {return {}, why}
	delete(parents, allocator)
	rows, rerr := make([]Row, len(kids), allocator)
	if rerr != .None {return {}, .Out_Of_Memory}
	for k, i in kids {rows[i] = make_row(&s.tasks[k.idx], an[k.idx], 0, k.pos)}
	out = Rows{allocator = allocator, version = s.version, rows = rows}
	for r in rows {out.lane_counts[r.status] += 1}
	return out, .None
}

// Direct children partitioned stably into the eleven lanes. Empty lanes show
// up through lane_counts.
board :: proc(s: ^State, parent: Task_ID, allocator := context.allocator) -> (out: Rows, reason: Reason) {
	flat, why := children(s, parent, allocator)
	if why != .None {return {}, why}
	defer rows_release(&flat)
	rows, err := make([]Row, len(flat.rows), allocator)
	if err != .None {return {}, .Out_Of_Memory}
	at := 0
	for lane in Status {
		for r in flat.rows {
			if r.status == lane {
				rows[at] = r
				at += 1
			}
		}
	}
	return Rows{allocator = allocator, version = s.version, rows = rows, lane_counts = flat.lane_counts}, .None
}

// Grouped topic lanes. Within each lane roots are items whose primary parent
// is absent from that lane; each cycle is broken at its least identifier for
// display only. Siblings follow placement order, preorder, depth per level.
lanes :: proc(s: ^State, topic: Topic_ID, allocator := context.allocator) -> (out: Rows, reason: Reason) {
	which, _ := topic_lookup(s, topic)
	if which == .Missing_Topic {return {}, .Missing_Topic}
	if which == .No_Anchor {return {}, .No_Anchor}
	n := len(s.tasks)
	an, aok := make([]Anomalies, n, allocator)
	if aok != .None {return {}, .Out_Of_Memory}
	defer delete(an, allocator)
	ctx := s^
	ctx.allocator = allocator
	parent_of, why := analyze(&ctx, an)
	if why != .None {return {}, why}
	defer delete(parent_of, allocator)

	rows, rerr := make([dynamic]Row, 0, n, allocator)
	seen, serr := make([]bool, n, allocator)
	stack, kerr := make([dynamic]Frame, 0, 16, allocator)
	if rerr != .None || serr != .None || kerr != .None {
		delete(rows)
		delete(seen, allocator)
		delete(stack)
		return {}, .Out_Of_Memory
	}
	defer delete(seen, allocator)
	defer delete(stack)

	lane_counts: [LANE_COUNT]int
	for lane in Status {
		before := len(rows)
		in_lane := proc(task: ^Task, which: Status, tp: Topic_ID) -> bool {return task.kind != .Topic && task.status == which && task.topic == tp}
		// Roots in identifier order, then the least identifier of each cycle.
		for pass in 0 ..< 2 {
			for i in 0 ..< n {
				if seen[i] || !in_lane(&s.tasks[i], lane, topic) {continue}
				p := int(parent_of[i])
				is_root := p < 0 || !in_lane(&s.tasks[p], lane, topic)
				if pass == 0 && !is_root {continue}
				if pass == 1 && !(.Cycle in an[i]) {continue}
				if !walk(s, i, parent_of, an, lane, topic, seen, &rows, &stack, allocator) {
					delete(rows)
					return {}, .Out_Of_Memory
				}
			}
		}
		// Anything still unseen hangs off a cycle through another lane.
		for i in 0 ..< n {
			if !seen[i] && in_lane(&s.tasks[i], lane, topic) {
				if !walk(s, i, parent_of, an, lane, topic, seen, &rows, &stack, allocator) {
					delete(rows)
					return {}, .Out_Of_Memory
				}
			}
		}
		lane_counts[lane] = len(rows) - before
	}
	return Rows{allocator = allocator, version = s.version, rows = rows[:], lane_counts = lane_counts}, .None
}

// Iterative preorder from one root. `seen` guards every item exactly once.
@(private)
walk :: proc(s: ^State, root: int, parent_of: []i32, an: []Anomalies, lane: Status, topic: Topic_ID, seen: []bool, rows: ^[dynamic]Row, stack: ^[dynamic]Frame, allocator: mem_allocator) -> bool {
	clear(stack)
	// Frame.next holds the depth of a pending item.
	append(stack, Frame{i32(root), 0})
	for len(stack^) > 0 {
		f := pop(stack)
		node := int(f.node)
		if seen[node] {continue}
		seen[node] = true
		t := &s.tasks[node]
		pos: u64
		if p := primary_index(t); p >= 0 {pos = t.locations[p].position}
		if _, err := append(rows, make_row(t, an[node], int(f.next), pos)); err != .None {return false}
		// Children of this node in this lane, pushed last-first so the
		// first sibling is visited first.
		kids, kerr := make([dynamic]Child, 0, 4, allocator)
		if kerr != .None {return false}
		for i in 0 ..< len(s.tasks) {
			c := &s.tasks[i]
			if seen[i] || c.kind == .Topic || c.status != lane || c.topic != topic || int(parent_of[i]) != node {continue}
			p := primary_index(c)
			if _, err := append(&kids, Child{i, c.locations[p].position, c.edit_version, c.id}); err != .None {
				delete(kids)
				return false
			}
		}
		slice.sort_by(kids[:], child_less)
		for k := len(kids) - 1; k >= 0; k -= 1 {
			if _, err := append(stack, Frame{i32(kids[k].idx), f.next + 1}); err != .None {
				delete(kids)
				return false
			}
		}
		delete(kids)
	}
	return true
}

// One item with placements, bounded ancestry, comments and links.
detail :: proc(s: ^State, id: Task_ID, allocator := context.allocator) -> (out: Detail, reason: Reason) {
	idx := find_task(s, id)
	if idx < 0 {return {}, .Missing_Task}
	an, aok := make([]Anomalies, len(s.tasks), allocator)
	if aok != .None {return {}, .Out_Of_Memory}
	defer delete(an, allocator)
	ctx := s^
	ctx.allocator = allocator
	parent_of, why := analyze(&ctx, an)
	if why != .None {return {}, why}
	defer delete(parent_of, allocator)

	t := &s.tasks[idx]
	out.allocator = allocator
	out.version = s.version
	pos: u64
	if p := primary_index(t); p >= 0 {pos = t.locations[p].position}
	out.row = make_row(t, an[idx], 0, pos)

	ok := true
	out.placements, ok = clone_slice(t.locations[:t.count], allocator)
	chain := make([dynamic]Task_ID, 0, 8, allocator)
	cur := parent_of[idx]
	for steps := 0; ok && cur >= 0 && steps < len(s.tasks) && int(cur) != idx; steps += 1 {
		if _, err := append(&chain, s.tasks[cur].id); err != .None {ok = false;break}
		cur = parent_of[cur]
	}
	if ok && cur >= 0 && int(cur) != idx {out.row.anomalies += {.Depth_Bound}}
	out.ancestors = chain[:]

	cl := make([dynamic]Comment, 0, 4, allocator)
	for c in s.comments {
		if c.task == id {
			if _, err := append(&cl, c); err != .None {ok = false;break}
		}
	}
	out.comments = cl[:]
	in_ := make([dynamic]Link, 0, 4, allocator)
	out_ := make([dynamic]Link, 0, 4, allocator)
	for l in s.links {
		if l.to == id {
			if _, err := append(&in_, l); err != .None {ok = false;break}
		}
		if l.from == id {
			if _, err := append(&out_, l); err != .None {ok = false;break}
		}
	}
	out.incoming, out.outgoing = in_[:], out_[:]
	if !ok {
		detail_release(&out)
		return {}, .Out_Of_Memory
	}
	return out, .None
}

@(private)
clone_slice :: proc(src: []$T, allocator: mem_allocator) -> ([]T, bool) {
	out, err := make([]T, len(src), allocator)
	if err != .None {return nil, false}
	copy(out, src)
	return out, true
}
