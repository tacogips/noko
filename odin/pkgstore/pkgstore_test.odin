#+test
package pkgstore

import "core:slice"
import "core:testing"

@(private = "file")
base :: proc(verb: Verb) -> Facts {
	return Facts{verb = verb, lock_valid = true, installed = true, dependencies_present = true, pin_matches = true, synced = true, rows_match = true}
}

@(private = "file")
expect :: proc(t: ^testing.T, f: Facts, outcome: Outcome, reason: Reason, loc := #caller_location) {
	o, r := decide(f)
	testing.expect_value(t, o, outcome, loc = loc)
	testing.expect_value(t, r, reason, loc = loc)
}

@(test)
every_refusal_has_one_reason :: proc(t: ^testing.T) {
	f := base(.Install)
	expect(t, f, .Refused, .Already_Installed)
	f.overwrite = true
	expect(t, f, .Committed, .None)
	f.dependencies_present = false
	expect(t, f, .Refused, .Missing_Dependency)
	f = base(.Ci)
	f.pin_matches = false
	expect(t, f, .Refused, .Stale_Pin)
	f = base(.Update)
	f.dry_run = true
	expect(t, f, .Planned, .None)
	f.installed = false
	expect(t, f, .Refused, .Not_Installed)
	f = base(.Remove)
	f.has_dependents = true
	expect(t, f, .Refused, .Has_Dependents)
	f = base(.Run)
	f.synced = false
	expect(t, f, .Refused, .Unsynced)
	for verb in ([]Verb{.Install, .Ci, .Update, .Remove, .Checkout, .Sync, .Run}) {
		broken := base(verb)
		broken.lock_valid = false
		expect(t, broken, .Refused, .Invalid_Lock)
		broken = base(verb)
		broken.pending = true
		expect(t, broken, .Refused, .Pending_Transaction)
	}
	expect(t, Facts{verb = .Temp_Run}, .Admitted, .None)
}

@(test)
sync_generation_never_decreases :: proc(t: ^testing.T) {
	first, write, reason := plan_sync({}, "a", true)
	testing.expect(t, write && reason == .None && first.generation == 1 && first.digest == "a")
	again, rewrite, _ := plan_sync(first, "a", true)
	testing.expect(t, !rewrite && again == first)
	repaired, repair, _ := plan_sync(first, "a", false)
	testing.expect(t, repair && repaired.generation == 2)
	moved, changed, _ := plan_sync(repaired, "b", true)
	testing.expect(t, changed && moved.generation == 3 && moved.digest == "b")
	last := Sync_State{true, "a", max(i64)}
	kept, wrote, exhausted := plan_sync(last, "b", true)
	testing.expect(t, !wrote && kept == last && exhausted == .Generation_Exhausted)
}

@(test)
pins_compare_every_field :: proc(t: ^testing.T) {
	locked := Pin{"a", "1", "sha256:x", "Source", "/p", ""}
	testing.expect(t, pin_matches(locked, locked))
	for other in ([]Pin{{"b", "1", "sha256:x", "Source", "/p", ""}, {"a", "2", "sha256:x", "Source", "/p", ""},
		{"a", "1", "sha256:y", "Source", "/p", ""}, {"a", "1", "sha256:x", "Archive", "/p", ""}, {"a", "1", "sha256:x", "Source", "/q", ""},
		{"a", "1", "sha256:x", "Source", "/p", "0123"}}) {
		testing.expect(t, !pin_matches(locked, other))
	}
}

@(test)
dependency_order_refuses_cycles_and_holes :: proc(t: ^testing.T) {
	nodes := []Node{{"a", {"b", "c"}}, {"b", {"c"}}, {"c", {}}}
	order, reason := dependency_order(nodes, "a")
	defer delete(order)
	testing.expect_value(t, reason, Reason.None)
	testing.expect(t, slice.equal(order, []string{"c", "b", "a"}))
	cycle, cycled := dependency_order([]Node{{"a", {"b"}}, {"b", {"a"}}}, "a")
	testing.expect(t, cycle == nil && cycled == .Dependency_Cycle)
	hole, missing := dependency_order([]Node{{"a", {"z"}}}, "a")
	testing.expect(t, hole == nil && missing == .Missing_Dependency)
	testing.expect(t, has_dependents(nodes, "c") && !has_dependents(nodes, "a"))
}

@(test)
reconcile_counts_and_selection :: proc(t: ^testing.T) {
	old := []Row{{"a", "1", "one", "", "x", true}, {"a", "1", "two", "", "y", true}, {"b", "1", "gone", "", "z", true}}
	want := []Row{{"a", "1", "one", "", "x", true}, {"a", "2", "two", "", "y", true}, {"c", "1", "new", "", "w", true}}
	d := reconcile(old, want)
	testing.expect_value(t, d, Delta{inserted = 1, updated = 1, unchanged = 1, pruned = 1})
	testing.expect(t, !rows_match(d) && rows_match(reconcile(want, want)))
	only, ok := select_workflow({"x"}, "pkg")
	testing.expect(t, ok && only == 0)
	named, found := select_workflow({"x", "pkg"}, "pkg")
	testing.expect(t, found && named == 1)
	_, ambiguous := select_workflow({"x", "y"}, "pkg")
	testing.expect(t, !ambiguous)
}
