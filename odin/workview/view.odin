// Pure bounded projections of one immutable board image for the local work
// operator. A terminal can reuse these procedures without argv parsing or
// JSON rendering. No OS, store or host imports. The caller allocator owns
// every projection; text borrows from the State, so release the View before
// the State. Reads never write, create or repair anything.
package workview

import wb "../workboard"

Query_Kind :: enum u8 {
	List,
	Lanes,
	Detail,
}

Query :: struct {
	kind:  Query_Kind,
	topic: wb.Topic_ID,
	task:  wb.Task_ID, // Detail only
}

Status :: enum u8 {
	Ok,
	Missing_Topic,
	No_Anchor,
	Missing_Task,
	Scope_Mismatch, // task exists in another topic; no content is projected
	Failed, // reason holds the workboard reason
}

Placement :: struct {
	parent:   wb.Task_ID,
	position: u64,
	primary:  bool,
}

Detail :: struct {
	row:        wb.Row,
	placements: []Placement, // placement order; foreign parents suppressed
	ancestors:  []wb.Task_ID, // nearest first, topic-local, bounded
	comments:   []wb.Comment, // creation order
	incoming:   []wb.Link, // other endpoint is topic-local
	outgoing:   []wb.Link,
	suppressed: int, // placements and links hidden because they leave the topic
}

View :: struct {
	allocator: wb.mem_allocator,
	kind:      Query_Kind,
	status:    Status,
	reason:    wb.Reason,
	version:   u64,
	anchor:    wb.Task_ID,
	rows:      []wb.Row, // list: ID order incl. anchor; lanes: lane order, no anchors
	counts:    [wb.LANE_COUNT]int, // non-anchor items per status, same for list and lanes
	items:     int, // non-anchor items
	detail:    Detail,
}

view_release :: proc(v: ^View) {
	delete(v.rows, v.allocator)
	delete(v.detail.placements, v.allocator)
	delete(v.detail.ancestors, v.allocator)
	delete(v.detail.comments, v.allocator)
	delete(v.detail.incoming, v.allocator)
	delete(v.detail.outgoing, v.allocator)
	v^ = {}
}

@(private)
local :: proc(s: ^wb.State, topic: wb.Topic_ID, id: wb.Task_ID) -> bool {
	i := wb.find_task(s, id)
	return i >= 0 && s.tasks[i].topic == topic
}

@(private)
reason_status :: proc(r: wb.Reason) -> Status {
	switch r {
	case .None: return .Ok
	case .Missing_Topic: return .Missing_Topic
	case .No_Anchor: return .No_Anchor
	case .Missing_Task: return .Missing_Task
	case .Scope_Mismatch: return .Scope_Mismatch
	case .Invalid, .Invalid_Parent, .Invalid_Text, .Invalid_Kind, .Invalid_ID, .Invalid_Status, .Invalid_Topic, .Stale_Version, .Stale_Revision, .Cycle, .Location_Cap, .Not_Located, .Illegal_Transition, .Self_Link, .Duplicate_Link, .Link_Cycle, .Already_Promoted, .Table_Full, .Overflow, .Corrupt_Graph, .Out_Of_Memory, .IO, .Corrupt, .Unsupported, .Busy, .Unsafe_Path, .Indeterminate, .Missing_Comment, .Stale_Generation, .Stale_Attempt, .Stale_History, .Not_Authorized, .Bad_Signature, .Bad_Evidence, .Foreign_Store, .Managed_Task, .Stale_Lease, .Lease_Expired, .Not_Interrupted, .Name_Busy, .Stale_Policy, .Inactive_Policy, .Bad_Predecessor, .Clock_Regressed, .Conflict:
		return .Failed
	}
	return .Failed
}

// project answers one query over one image. The topic is classified first
// with topic_lookup: a missing topic and a registered topic without an
// anchor are distinct answers and project nothing.
project :: proc(s: ^wb.State, q: Query, allocator := context.allocator) -> (v: View) {
	v.allocator = allocator
	v.kind = q.kind
	v.version = s.version
	which, anchor := wb.topic_lookup(s, q.topic)
	switch which {
	case .Missing_Topic:
		v.status = .Missing_Topic
		return
	case .No_Anchor:
		v.status = .No_Anchor
		return
	case .Anchored:
		v.anchor = anchor
	}
	switch q.kind {
	case .List:
		rows, why := wb.list(s, q.topic, nil, allocator)
		if why != .None {
			v.status, v.reason = reason_status(why), why
			return
		}
		v.rows = rows.rows
		for r in v.rows {
			if r.kind != .Topic {
				v.counts[r.status] += 1
				v.items += 1
			}
		}
	case .Lanes:
		rows, why := wb.lanes(s, q.topic, allocator)
		if why != .None {
			v.status, v.reason = reason_status(why), why
			return
		}
		v.rows = rows.rows
		for r in v.rows {
			v.counts[r.status] += 1
			v.items += 1
		}
	case .Detail:
		v.items = 0
		project_detail(s, q, &v)
	}
	return
}

@(private)
project_detail :: proc(s: ^wb.State, q: Query, v: ^View) {
	allocator := v.allocator
	idx := wb.find_task(s, q.task)
	if idx < 0 {
		v.status = .Missing_Task
		return
	}
	if s.tasks[idx].topic != q.topic {
		v.status = .Scope_Mismatch
		return
	}
	d, why := wb.detail(s, q.task, allocator)
	if why != .None {
		v.status, v.reason = reason_status(why), why
		return
	}
	defer wb.detail_release(&d)

	out := Detail{row = d.row}
	ok := true
	hidden := 0
	places := make([dynamic]Placement, 0, len(d.placements), allocator)
	for p in d.placements {
		if p.parent != 0 && !local(s, q.topic, p.parent) {
			hidden += 1
			continue
		}
		if _, err := append(&places, Placement{p.parent, p.position, p.primary}); err != .None {ok = false}
	}
	anc := make([dynamic]wb.Task_ID, 0, len(d.ancestors), allocator)
	for a in d.ancestors {
		if !local(s, q.topic, a) {break}
		if _, err := append(&anc, a); err != .None {ok = false}
	}
	cms := make([dynamic]wb.Comment, 0, len(d.comments), allocator)
	for c in d.comments {
		if _, err := append(&cms, c); err != .None {ok = false}
	}
	inc := make([dynamic]wb.Link, 0, len(d.incoming), allocator)
	for l in d.incoming {
		if !local(s, q.topic, l.from) {
			hidden += 1
			continue
		}
		if _, err := append(&inc, l); err != .None {ok = false}
	}
	outg := make([dynamic]wb.Link, 0, len(d.outgoing), allocator)
	for l in d.outgoing {
		if !local(s, q.topic, l.to) {
			hidden += 1
			continue
		}
		if _, err := append(&outg, l); err != .None {ok = false}
	}
	out.placements, out.ancestors, out.comments, out.incoming, out.outgoing = places[:], anc[:], cms[:], inc[:], outg[:]
	out.suppressed = hidden
	if !ok {
		delete(out.placements, allocator)
		delete(out.ancestors, allocator)
		delete(out.comments, allocator)
		delete(out.incoming, allocator)
		delete(out.outgoing, allocator)
		v.status, v.reason = .Failed, .Out_Of_Memory
		return
	}
	v.detail = out
	v.items = 1
}
