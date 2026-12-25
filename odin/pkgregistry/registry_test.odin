#+test
package pkgregistry

import "base:runtime"
import "core:mem"
import "core:testing"

@(private = "file")
refuse_memory :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	return nil, .Out_Of_Memory
}

@(test)
removal_keeps_unselected_rows_in_order :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	rows := []Row{{id = "a", url = "u1"}, {id = "b", url = "u2"}, {id = "c", url = "u3"}}
	kept, outcome := plan_removal(rows, "b", "", false, false)
	testing.expect_value(t, outcome, Removal.Commit)
	testing.expect_value(t, len(kept), 2)
	testing.expect_value(t, kept[0].id, "a")
	testing.expect_value(t, kept[1].id, "c")
	_, checked := plan_removal(rows, "a", "u1", true, true)
	testing.expect_value(t, checked, Removal.Checked)
	_, wrong_url := plan_removal(rows, "a", "u2", true, false)
	testing.expect_value(t, wrong_url, Removal.Missing)
	_, absent := plan_removal(rows, "z", "", false, false)
	testing.expect_value(t, absent, Removal.Missing)
	last, emptied := plan_removal(rows[:1], "a", "", false, false)
	testing.expect_value(t, emptied, Removal.Commit)
	testing.expect_value(t, len(last), 0)
	_, starved := plan_removal(rows, "a", "", false, false, runtime.Allocator{refuse_memory, nil})
	testing.expect_value(t, starved, Removal.Exhausted)
}

@(test)
rows_are_admitted_selected_and_filtered :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	rows := []Row {
		{id = "one", url = "https://github.com/Owner/repo", branch = "main"},
		{id = "two", url = "https://github.com/owner/other.git", branch = "release/1"},
	}
	testing.expect_value(t, problem(rows), "")
	testing.expect_value(t, problem({rows[0], rows[0]}), "duplicate registry ID")
	testing.expect_value(t, problem({{id = "x", url = "http://github.com/a/b", branch = "main"}}), "invalid registry URL")
	testing.expect_value(t, problem({{id = "x", url = "https://github.com/a/b", branch = "../x"}}), "invalid registry branch")
	testing.expect_value(t, len(filter(rows, "one", true, "https://github.com/owner/other.git", true)), 0)
	testing.expect_value(t, len(filter(rows, "", false, "", false)), 2)
	chosen, err := select_rows(rows, "https://github.com/owner/REPO")
	testing.expect_value(t, err, "")
	testing.expect_value(t, chosen[0].id, "one")
	_, missing := select_rows(rows, "absent")
	testing.expect_value(t, missing, "package registry not found: absent")
}
