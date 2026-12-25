#+test
package workview

import wb "../workboard"
import "core:testing"

topic :: proc(text: string) -> wb.Topic_ID {
	id, _ := wb.topic_make(text)
	return id
}

must :: proc(t: ^testing.T, s: ^wb.State, cmd: wb.Command) -> wb.Result {
	r := wb.apply(s, s.version, cmd)
	testing.expect_value(t, r.reason, wb.Reason.None)
	return r
}

@(test)
missing_and_anchorless_topics_are_distinct :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a := topic("topic:a")
	v := project(&s, Query{kind = .List, topic = a})
	testing.expect_value(t, v.status, Status.Missing_Topic)
	view_release(&v)
	must(t, &s, wb.Register_Topic{a})
	for kind in ([]Query_Kind{.List, .Lanes, .Detail}) {
		v = project(&s, Query{kind = kind, topic = a, task = 1})
		testing.expect_value(t, v.status, Status.No_Anchor)
		testing.expect_value(t, len(v.rows), 0)
		view_release(&v)
	}
	// Reads changed nothing.
	testing.expect_value(t, s.version, u64(1))
	testing.expect_value(t, len(s.tasks), 0)
}

@(test)
list_lanes_and_detail_agree :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a, b := topic("topic:a"), topic("topic:b")
	root := must(t, &s, wb.Create{topic = a, kind = .Project, title = "root"})
	child := must(t, &s, wb.Create{topic = a, kind = .Task, title = "child", parent = root.task})
	other := must(t, &s, wb.Create{topic = b, kind = .Task, title = "foreign"})

	lv := project(&s, Query{kind = .List, topic = a})
	defer view_release(&lv)
	nv := project(&s, Query{kind = .Lanes, topic = a})
	defer view_release(&nv)
	testing.expect_value(t, lv.status, Status.Ok)
	testing.expect_value(t, nv.status, Status.Ok)
	// List holds the anchor plus two items in ID order; lanes omit the anchor.
	testing.expect_value(t, len(lv.rows), 3)
	testing.expect_value(t, len(nv.rows), 2)
	testing.expect_value(t, lv.items, 2)
	testing.expect_value(t, nv.items, 2)
	testing.expect_value(t, lv.counts, nv.counts)
	testing.expect(t, lv.anchor != 0 && lv.anchor == nv.anchor)
	testing.expect_value(t, lv.rows[0].kind, wb.Kind.Topic)
	for r in nv.rows {
		testing.expect(t, r.kind != .Topic && r.id != other.task)
	}
	testing.expect_value(t, nv.rows[0].id, root.task)
	testing.expect_value(t, nv.rows[0].depth, 0)
	testing.expect_value(t, nv.rows[1].id, child.task)
	testing.expect_value(t, nv.rows[1].depth, 1)

	dv := project(&s, Query{kind = .Detail, topic = a, task = child.task})
	defer view_release(&dv)
	testing.expect_value(t, dv.status, Status.Ok)
	testing.expect_value(t, dv.detail.row.id, child.task)
	testing.expect_value(t, dv.detail.row.revision, nv.rows[1].revision)
	testing.expect_value(t, len(dv.detail.placements), 1)
	testing.expect(t, dv.detail.placements[0].parent == root.task && dv.detail.placements[0].primary)
	testing.expect_value(t, len(dv.detail.ancestors), 2) // root, then the anchor
	testing.expect_value(t, dv.detail.ancestors[0], root.task)
	testing.expect_value(t, dv.detail.ancestors[1], lv.anchor)
}

@(test)
foreign_and_absent_detail_project_nothing :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a, b := topic("topic:a"), topic("topic:b")
	must(t, &s, wb.Create{topic = a, kind = .Task, title = "mine"})
	alien := must(t, &s, wb.Create{topic = b, kind = .Task, title = "secret title"})
	must(t, &s, wb.Add_Comment{task = alien.task, body = "secret body"})
	v := project(&s, Query{kind = .Detail, topic = a, task = alien.task})
	defer view_release(&v)
	testing.expect_value(t, v.status, Status.Scope_Mismatch)
	testing.expect_value(t, v.detail.row.id, wb.Task_ID(0))
	testing.expect_value(t, len(v.detail.comments), 0)
	v2 := project(&s, Query{kind = .Detail, topic = a, task = 999})
	defer view_release(&v2)
	testing.expect_value(t, v2.status, Status.Missing_Task)
}

@(test)
corrupt_edges_never_leak_foreign_data :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a, b := topic("topic:a"), topic("topic:b")
	mine := must(t, &s, wb.Create{topic = a, kind = .Task, title = "mine"})
	alien := must(t, &s, wb.Create{topic = b, kind = .Task, title = "other"})
	// Corrupt the image in memory only: a placement under a foreign parent and
	// a link whose far endpoint belongs to the other topic.
	i := wb.find_task(&s, mine.task)
	s.tasks[i].locations[s.tasks[i].count] = wb.Location{parent = alien.task, position = 0, primary = false}
	s.tasks[i].count += 1
	append(&s.links, wb.Link{id = 1, from = mine.task, to = alien.task})
	v := project(&s, Query{kind = .Detail, topic = a, task = mine.task})
	defer view_release(&v)
	if v.status == .Ok {
		for p in v.detail.placements {
			testing.expect(t, p.parent != alien.task)
		}
		for l in v.detail.outgoing {
			testing.expect(t, l.to != alien.task)
		}
		testing.expect(t, v.detail.suppressed >= 2)
	} else {
		// Refusing the corrupt image is also safe, provided nothing leaks.
		testing.expect_value(t, v.status, Status.Failed)
		testing.expect_value(t, len(v.detail.placements), 0)
	}
}
