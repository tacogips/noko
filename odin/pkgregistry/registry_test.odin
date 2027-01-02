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
	removal_cases(t)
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

	// An unconfigured repository builds its row and then its ID. Either refused
	// selects nothing, and "" never stands for a refusal.
	url := "https://github.com/nobody/else"
	for ordinal in 1 ..= 2 {
		state := Nth_Refusal{backing = context.allocator, refuse_at = ordinal}
		selected, problem := select_rows(rows, url, mem.Allocator{refuse_nth, &state})
		testing.expectf(t, state.calls >= ordinal, "%d: not reached", ordinal)
		testing.expectf(t, len(selected) == 0 && problem == "out of memory", "%d: %v %q", ordinal, selected, problem)
	}
	state := Nth_Refusal{backing = context.allocator, refuse_at = 1}
	_, unformatted := select_rows(rows, "absent", mem.Allocator{refuse_nth, &state})
	testing.expect_value(t, unformatted, "package registry not found")

	generated, problem := select_rows(rows, url)
	testing.expect_value(t, problem, "")
	if !testing.expect_value(t, len(generated), 1) {return}
	testing.expect_value(t, generated[0], Row{id = "github-nobody-else", url = url, branch = "main"})
	configured, _ := select_rows(rows, "two")
	testing.expect(t, len(configured) == 1 && raw_data(configured) == raw_data(rows[1:]), "a configured row is borrowed")
	generation_cases(t)
}

@(private = "file")
Nth_Refusal :: struct {
	backing:          mem.Allocator,
	calls, refuse_at: int,
}

@(private = "file")
refuse_nth :: proc(data: rawptr, mode: mem.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, mem.Allocator_Error) {
	s := (^Nth_Refusal)(data)
	#partial switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		s.calls += 1
		if s.calls == s.refuse_at {return nil, .Out_Of_Memory}
	}
	return s.backing.procedure(s.backing.data, mode, size, alignment, old, old_size, loc)
}

@(private = "file")
generation_cases :: proc(t: ^testing.T) {
	generations := [?]u64{0, 1, 2, max(u64)}
	flags := [?]bool{false, true}
	visited, accepted := 0, 0
	for ticket in generations {
		for active in generations {
			for unchanged in flags {
				for cancelled in flags {
					got := current_generation(ticket, active, unchanged, cancelled)
					want := unchanged && !cancelled && (
						(ticket == 1 && active == 1) || (ticket == 2 && active == 2) ||
						(ticket == max(u64) && active == max(u64)))
					testing.expectf(t, got == want, "ticket %v, active %v, unchanged %v, cancelled %v: wanted %v, got %v",
						ticket, active, unchanged, cancelled, want, got)
					visited += 1
					if got {accepted += 1}
				}
			}
		}
	}
	testing.expect_value(t, visited, 64)
	testing.expect_value(t, accepted, 3)

	pins := [?]struct{expected, observed: string, matches: bool}{
		{"pin", "pin", true}, {"pin", "pit", false}, {"pin", "pi", false}, {"", "pin", false},
	}
	for c in pins {
		testing.expectf(t, raw_pin_matches(c.expected, c.observed) == c.matches,
			"%q and %q: wanted match %v", c.expected, c.observed, c.matches)
	}
	testing.expect_value(t, len(pins), 4)
}

@(private = "file")
removal_cases :: proc(t: ^testing.T) {
	rows := [4]Row{{id = "a", url = "u1"}, {id = "b", url = "u2"}, {id = "a", url = "u3"}, {id = "c", url = "u4"}}
	cases := [?]struct{url: string, check: bool, outcome: Removal, want: []Row}{
		{"", false, .Commit, {{id = "b", url = "u2"}, {id = "c", url = "u4"}}},
		{"u3", false, .Commit, {{id = "a", url = "u1"}, {id = "b", url = "u2"}, {id = "c", url = "u4"}}},
		{"u1", true, .Checked, {{id = "b", url = "u2"}, {id = "a", url = "u3"}, {id = "c", url = "u4"}}},
	}
	visited := 0
	for c in cases {
		got, outcome := plan_removal(rows[:], "a", c.url, c.url != "", c.check)
		testing.expect_value(t, outcome, c.outcome)
		if testing.expect_value(t, len(got), len(c.want)) {
			for want, i in c.want {testing.expect_value(t, got[i], want)}
		}
		visited += 1
	}
	testing.expect_value(t, visited, 3)
	testing.expect_value(t, rows, [4]Row{
		{id = "a", url = "u1"}, {id = "b", url = "u2"}, {id = "a", url = "u3"}, {id = "c", url = "u4"},
	})
	kept := rows[:]
	expected_sizes := [3]int{2, 1, 0}
	outcome: Removal
	for id, i in ([?]string{"a", "b", "c"}) {
		kept, outcome = plan_removal(kept, id, "", false, false)
		testing.expect_value(t, outcome, Removal.Commit)
		testing.expect_value(t, len(kept), expected_sizes[i])
		visited += 1
	}
	testing.expect_value(t, visited, 6)
	_, outcome = plan_removal(kept, "c", "", false, false)
	testing.expect_value(t, outcome, Removal.Missing)
}
