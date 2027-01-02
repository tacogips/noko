#+test
package workview

import wb "../workboard"
import "core:testing"

// Task and public identifier order differ, as do position and update order.
@(private = "file")
tie_board :: proc(t: ^testing.T, s: ^wb.State, reg: ^wb.Registry) {
	topic, _ := wb.topic_make("topic:demo")
	// Anchor, then parent 2 and four children 3 to 6 of the parent.
	for i in 0 ..< 5 {
		r := wb.public_apply(s, wb.Public_Create{topic = topic, kind = .Task, title = "item", parent = i == 0 ? 0 : 2, status = .Todo, anchor_title = "demo"})
		testing.expect_value(t, r.reason, wb.Reason.None)
	}
	updated := [6]i64{0, 0, 10, 10, 20, 30}
	random := [6]u8{1, 2, 9, 3, 4, 5}
	for task, i in s.tasks {
		append(&reg.items, wb.Item_Record{task.id, wb.public_make(1, {0 = 0, 9 = random[i]}), 0, updated[i]})
	}
	for &task in s.tasks[2:] {task.locations[0].position = 0}
	s.tasks[5].locations[0].position = 1
}

// The historical lane tie case: position first, then latest update, then
// public identifier.
@(test)
public_children_break_ties_by_update_then_public_identifier :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	reg: wb.Registry
	defer wb.registry_release(&reg)
	tie_board(t, &s, &reg)
	items, why := public_select(&s, &reg, wb.Public_Selection{parent = 2})
	defer delete(items)
	testing.expect_value(t, why, wb.Reason.None)
	got: [4]wb.Task_ID
	for item, i in items {got[i] = item.row.id}
	// 5 is newest at position 0; 4 and 3 tie and sort by public identifier;
	// 6 has the later position despite the latest update.
	testing.expect_value(t, got, [4]wb.Task_ID{5, 4, 3, 6})
}

// Whole reads and child reads order the same items differently.
@(test)
public_select_orders_all_by_identifier_and_children_by_placement :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	reg: wb.Registry
	defer wb.registry_release(&reg)
	topic, _ := wb.topic_make("topic:demo")
	// Anchor 1, then parent 2 and its three children 3 to 5.
	for i in 0 ..< 4 {
		r := wb.public_apply(&s, wb.Public_Create{topic = topic, kind = .Task, title = "item", parent = i == 0 ? 0 : 2, status = .Todo, anchor_title = "demo"})
		testing.expect_value(t, r.reason, wb.Reason.None)
	}
	updated := [5]i64{0, 0, 10, 30, 20}
	for task, i in s.tasks {
		append(&reg.items, wb.Item_Record{task.id, wb.public_make(1, {9 = u8(i + 1)}), 0, updated[i]})
	}
	s.tasks[2].locations[0].position = 0
	s.tasks[3].locations[0].position = 1
	s.tasks[4].locations[0].position = 0

	all, all_why := public_select(&s, &reg, wb.Public_Selection{all = true})
	defer delete(all)
	testing.expect_value(t, all_why, wb.Reason.None)
	testing.expect_value(t, len(all), 5)
	if len(all) == 5 {
		got: [5]wb.Task_ID
		for item, i in all {got[i] = item.row.id}
		testing.expect_value(t, got, [5]wb.Task_ID{1, 2, 3, 4, 5})
	}

	children, children_why := public_select(&s, &reg, wb.Public_Selection{parent = 2})
	defer delete(children)
	testing.expect_value(t, children_why, wb.Reason.None)
	testing.expect_value(t, len(children), 3)
	if len(children) == 3 {
		got: [3]wb.Task_ID
		for item, i in children {got[i] = item.row.id}
		testing.expect_value(t, got, [3]wb.Task_ID{5, 3, 4})
	}
}

// A whole-board selection ignores placement and orders by public identifier.
@(test)
public_whole_selection_orders_by_public_identifier :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	reg: wb.Registry
	defer wb.registry_release(&reg)
	topic, _ := wb.topic_make("topic:demo")
	for i in 0 ..< 5 {
		r := wb.public_apply(&s, wb.Public_Create{topic = topic, kind = .Task, title = "item", parent = i == 0 ? 0 : 2, status = .Todo, anchor_title = "demo"})
		testing.expect_value(t, r.reason, wb.Reason.None)
	}
	random := [6]u8{1, 2, 9, 3, 4, 5}
	for task, i in s.tasks {
		append(&reg.items, wb.Item_Record{task.id, wb.public_make(1, {0 = 0, 9 = random[i]}), 0, 0})
	}
	items, why := public_select(&s, &reg, wb.Public_Selection{all = true})
	defer delete(items)
	testing.expect_value(t, why, wb.Reason.None)
	if !testing.expect_value(t, len(items), 6) {return}
	got: [6]wb.Task_ID
	for item, i in items {got[i] = item.row.id}
	testing.expect_value(t, got, [6]wb.Task_ID{1, 2, 4, 5, 6, 3})
}

// The other ordering: a read of every item ignores position and update time.
@(test)
public_whole_reads_order_by_public_identifier :: proc(t: ^testing.T) {
	s := wb.state_init()
	defer wb.state_release(&s)
	reg: wb.Registry
	defer wb.registry_release(&reg)
	tie_board(t, &s, &reg)
	items, why := public_select(&s, &reg, wb.Public_Selection{all = true})
	defer delete(items)
	testing.expect_value(t, why, wb.Reason.None)
	if !testing.expect_value(t, len(items), 6) {return}
	got: [6]wb.Task_ID
	for item, i in items {got[i] = item.row.id}
	testing.expect_value(t, got, [6]wb.Task_ID{1, 2, 4, 5, 6, 3})

	one, one_why := public_select(&s, &reg, wb.Public_Selection{one = 4})
	defer delete(one)
	testing.expect_value(t, one_why, wb.Reason.None)
	if !testing.expect_value(t, len(one), 1) {return}
	testing.expect_value(t, one[0].row.id, wb.Task_ID(4))
}

@(test)
public_time_is_rfc3339_utc :: proc(t: ^testing.T) {
	buf: [PUBLIC_TIME_BYTES]u8
	testing.expect_value(t, public_time(0, &buf), "1970-01-01T00:00:00.000000000+00:00")
	testing.expect_value(t, public_time(951_827_696_000_000_007, &buf), "2000-02-29T12:34:56.000000007+00:00")
	testing.expect_value(t, public_time(1_735_689_599_999_999_999, &buf), "2024-12-31T23:59:59.999999999+00:00")
}
