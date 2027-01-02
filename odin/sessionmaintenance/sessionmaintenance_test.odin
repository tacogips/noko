#+test
package sessionmaintenance

import "core:testing"

@(private = "file")
base_reconcile :: proc() -> Reconcile_Facts {
	return {
		fence = {owner_held = true, expected_revision = 1, revision = 1},
		clock = {same_boot = true, now_ms = 10, tick_ms = 10},
		supported = true, idle = true, task_free = true, timeout_next = true, apply = true,
	}
}

@(private = "file")
base_prune :: proc() -> Prune_Facts {
	return {
		fence = {owner_held = true, expected_revision = 2, revision = 2},
		clock = {same_boot = true, now_ms = 10, tick_ms = 10},
		terminal = true, supported = true, independent = true, task_free = true, selected = true,
		present = true, marker = .Match, remaining = 1, apply = true,
	}
}

@(test)
age_is_inclusive_checked_and_monotonic :: proc(t: ^testing.T) {
	c := Clock{same_boot = true, now_ms = MS_PER_HOUR + 5, tick_ms = 5}
	testing.expect(t, old_enough(c, 1))
	c.now_ms -= 1
	testing.expect(t, !old_enough(c, 1))
	testing.expect(t, old_enough(c, 0))
	testing.expect(t, !old_enough({same_boot = false, now_ms = 9, tick_ms = 1}, 0))
	testing.expect(t, !old_enough({same_boot = true, now_ms = 1, tick_ms = 9}, 0))
	_, ok := hours_ms(max(u64))
	testing.expect(t, !ok)
}

@(test)
reconcile_commits_only_the_fenced_expired_idle_run :: proc(t: ^testing.T) {
	testing.expect_value(t, reconcile_decide(base_reconcile()), Reconcile_Decision{.Candidate, true})
	f := base_reconcile()
	f.apply = false
	testing.expect_value(t, reconcile_decide(f), Reconcile_Decision{.Candidate, false})
	f = base_reconcile()
	f.fence.owner_held = false
	testing.expect_value(t, reconcile_decide(f).reason, Reconcile_Reason.Locked)
	f = base_reconcile()
	f.fence.revision = 2
	testing.expect_value(t, reconcile_decide(f), Reconcile_Decision{.Changed, false})
	for i in 0 ..< 6 {
		f = base_reconcile()
		switch i {
		case 0: f.terminal = true
		case 1: f.supported = false
		case 2: f.idle = false
		case 3: f.task_free = false
		case 4: f.timeout_next = false
		case 5: f.hours = 1
		}
		testing.expect_value(t, reconcile_decide(f), Reconcile_Decision{.Protected, false})
	}

	// The configured database row carries its own fence.
	row := Sqlite_Reconcile_Facts{
		local_owner = true, expected_running = true, observed_running = true,
		status_unchanged = true, updated_at_unchanged = true, old_enough_utc = true, apply = true,
	}
	testing.expect_value(t, sqlite_reconcile_decide(row), Sqlite_Reconcile_Decision{.Candidate, true})
	preview := row
	preview.apply = false
	testing.expect_value(t, sqlite_reconcile_decide(preview), Sqlite_Reconcile_Decision{.Candidate, false})
	for i in 0 ..< 8 {
		g := row
		reason := Sqlite_Reconcile_Reason.Protected
		switch i {
		case 0: g.local_owner = false
		case 1: g.locked, reason = true, .Locked_Or_Retired
		case 2: g.retired, reason = true, .Locked_Or_Retired
		case 3: g.status_unchanged, reason = false, .Changed
		case 4: g.updated_at_unchanged, reason = false, .Changed
		case 5: g.expected_running = false
		case 6: g.observed_running = false
		case 7: g.old_enough_utc = false
		}
		testing.expect_value(t, sqlite_reconcile_decide(g), Sqlite_Reconcile_Decision{reason, false})
	}
	testing.expect_value(t, sqlite_reconcile_decide({}), Sqlite_Reconcile_Decision{.Protected, false})
}

@(test)
marker_decides_before_layout_and_kept_entries_spend_nothing :: proc(t: ^testing.T) {
	testing.expect_value(t, ownership(.Match, false), Keep.None)
	testing.expect_value(t, ownership(.Foreign, true), Keep.Foreign)
	testing.expect_value(t, ownership(.Unreadable, true), Keep.Unreadable)
	testing.expect_value(t, ownership(.Absent, true), Keep.None)
	testing.expect_value(t, ownership(.Absent, false), Keep.Not_Bound)
	testing.expect_value(t, prune_decide(base_prune()), Prune_Decision{.Eligible, .None, true, 0})
	f := base_prune()
	f.marker = .Foreign
	testing.expect_value(t, prune_decide(f), Prune_Decision{.Kept, .Foreign, false, 1})
	f = base_prune()
	f.present = false
	testing.expect_value(t, prune_decide(f), Prune_Decision{.Absent, .None, false, 1})
	f = base_prune()
	f.remaining = 0
	testing.expect_value(t, prune_decide(f).reason, Prune_Reason.Over_Limit)
	f = base_prune()
	f.apply = false
	testing.expect_value(t, prune_decide(f), Prune_Decision{.Eligible, .None, false, 0})
	for i in 0 ..< 5 {
		f = base_prune()
		switch i {
		case 0: f.terminal = false
		case 1: f.supported = false
		case 2: f.independent = false
		case 3: f.task_free = false
		case 4: f.selected = false
		}
		testing.expect_value(t, prune_decide(f).reason, Prune_Reason.Protected)
	}
	testing.expect(t, candidate_before(1, 9, 2, 1))
	testing.expect(t, candidate_before(1, 2, 1, 3))
	testing.expect(t, !candidate_before(1, 3, 1, 3))
}
