#+test
package workview

import wb "../workboard"
import "core:testing"

@(private = "file")
ids :: proc(v: ^View, out: []wb.Task_ID) -> int {
	for r, i in v.rows {
		if i < len(out) {out[i] = r.id}
	}
	return len(v.rows)
}

@(private = "file")
expect_rows :: proc(t: ^testing.T, s: ^wb.State, q: Query, want: []wb.Task_ID, loc := #caller_location) {
	v := project(s, q)
	defer view_release(&v)
	testing.expect_value(t, v.status, Status.Ok, loc = loc)
	got: [16]wb.Task_ID
	n := ids(&v, got[:])
	testing.expect_value(t, n, len(want), loc = loc)
	for w, i in want {testing.expect_value(t, got[i], w, loc = loc)}
	items := 0
	for r in v.rows {
		if r.kind != .Topic {items += 1}
	}
	testing.expect_value(t, v.items, items, loc = loc)
}

@(test)
selection_intersects_topic_placement_and_current_status :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a, b := topic("topic:a"), topic("topic:b")
	root := must(t, &s, wb.Create{topic = a, kind = .Project, title = "root"}).task
	other := must(t, &s, wb.Create{topic = a, kind = .Project, title = "other"}).task
	child := must(t, &s, wb.Create{topic = a, kind = .Task, title = "child", parent = root}).task
	grand := must(t, &s, wb.Create{topic = a, kind = .Task, title = "grand", parent = child}).task
	shared := must(t, &s, wb.Create{topic = a, kind = .Task, title = "shared", parent = other}).task
	secret := must(t, &s, wb.Create{topic = b, kind = .Task, title = "secret"}).task
	must(t, &s, wb.Locate{shared, root})
	must(t, &s, wb.Set_Status{child, .Todo, 0})
	anchor := project(&s, Query{kind = .List, topic = a})
	anchor_id := anchor.anchor
	view_release(&anchor)

	expect_rows(t, &s, Query{kind = .List, topic = a, children = true}, {root, other})
	expect_rows(t, &s, Query{kind = .List, topic = a, parent = root}, {child, shared})
	expect_rows(t, &s, Query{kind = .List, topic = a, parent = root, filter = wb.Status.Todo}, {child})
	expect_rows(t, &s, Query{kind = .List, topic = a, parent = root, filter = wb.Status.Done}, {})
	expect_rows(t, &s, Query{kind = .List, topic = a, filter = wb.Status.Backlog}, {anchor_id, root, other, grand, shared})

	denied := project(&s, Query{kind = .List, topic = a, parent = secret})
	defer view_release(&denied)
	testing.expect_value(t, denied.status, Status.Scope_Mismatch)
	testing.expect_value(t, len(denied.rows), 0)
	missing := project(&s, Query{kind = .List, topic = a, parent = 999})
	defer view_release(&missing)
	testing.expect_value(t, missing.status, Status.Missing_Task)

	// A registered topic without an anchor refuses and creates nothing.
	empty := topic("topic:empty")
	must(t, &s, wb.Register_Topic{empty})
	version, tasks := s.version, len(s.tasks)
	unanchored := project(&s, Query{kind = .List, topic = empty, children = true})
	defer view_release(&unanchored)
	testing.expect_value(t, unanchored.status, Status.No_Anchor)
	testing.expect(t, s.version == version && len(s.tasks) == tasks)
}

@(test)
rows_and_detail_carry_their_own_references :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a := topic("topic:a")
	first := must(t, &s, wb.Create{topic = a, kind = .Task, title = "first"}).task
	second := must(t, &s, wb.Create{topic = a, kind = .Task, title = "second"}).task
	must(t, &s, wb.Add_External{a, second, .Note, "n"})
	must(t, &s, wb.Add_External{a, second, .Drone, "d"})
	list := project(&s, Query{kind = .List, topic = a, children = true})
	defer view_release(&list)
	testing.expect_value(t, len(row_externals(&list, 0)), 0)
	testing.expect_value(t, len(row_externals(&list, 1)), 2)
	testing.expect_value(t, list.rows[0].id, first)
	detail := project(&s, Query{kind = .Detail, topic = a, task = second})
	defer view_release(&detail)
	got := row_externals(&detail, 0)
	testing.expect_value(t, len(got), 2)
	testing.expect_value(t, got[0].target, "d")
	testing.expect_value(t, got[1].target, "n")
}

// Public edits append distinct positions, so the tie is set on the image.
// Order is position, then newest edit, then identifier.
@(test)
selected_children_keep_placement_order_through_ties :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	a := topic("topic:a")
	root := must(t, &s, wb.Create{topic = a, kind = .Project, title = "root"}).task
	old := must(t, &s, wb.Create{topic = a, kind = .Task, title = "old", parent = root}).task
	low := must(t, &s, wb.Create{topic = a, kind = .Task, title = "low", parent = root}).task
	high := must(t, &s, wb.Create{topic = a, kind = .Task, title = "high", parent = root}).task
	for id in ([]wb.Task_ID{old, low, high}) {
		row := &s.tasks[wb.find_task(&s, id)]
		row.locations[0].position = 0
		row.edit_version = id == old ? 1 : 9
	}
	expect_rows(t, &s, Query{kind = .List, topic = a, parent = root}, {low, high, old})
	expect_rows(t, &s, Query{kind = .List, topic = a, parent = root, filter = wb.Status.Backlog}, {low, high, old})
}
