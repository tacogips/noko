#+test
package taskcommand

import "core:testing"

@(test)
run_custody_commits_before_delivery_and_drains_after_close :: proc(t: ^testing.T) {
	c: Run_Custody
	a, first := custody_reserve(&c)
	b, second := custody_reserve(&c)
	_, third := custody_reserve(&c)
	testing.expect(t, first && second && !third)
	testing.expect(t, !custody_deliver(&c, a))
	testing.expect(t, custody_finish_admission(&c, a, .Committed))
	testing.expect(t, custody_deliver(&c, a))
	testing.expect(t, custody_finish_admission(&c, b, .Committed))
	testing.expect(t, !custody_deliver(&c, b))
	custody_close(&c)
	_, reopened := custody_reserve(&c)
	testing.expect(t, !reopened)
	testing.expect(t, custody_finish_execution(&c, a, true))
	testing.expect(t, custody_deliver(&c, b))
	testing.expect(t, custody_finish_execution(&c, b, false))
	testing.expect(t, custody_matches(&c, b, .Unresolved))
	testing.expect(t, !custody_finish_execution(&c, b, true))
}

@(test)
run_custody_rejects_stale_tickets_and_late_admission :: proc(t: ^testing.T) {
	c: Run_Custody
	original, _ := custody_reserve(&c)
	testing.expect(t, custody_finish_admission(&c, original, .Rolled_Back))
	current, _ := custody_reserve(&c)
	testing.expect_value(t, current.slot, original.slot)
	testing.expect(t, original.id < current.id)
	testing.expect(t, !custody_finish_admission(&c, original, .Committed))
	custody_close(&c)
	testing.expect(t, !custody_finish_admission(&c, current, .Committed))
	testing.expect(t, custody_finish_admission(&c, current, .Unknown))
	testing.expect(t, custody_matches(&c, current, .Unresolved))
	testing.expect_value(t, custody_next(&c), Custody_Ticket{})
}

@(test)
run_custody_requires_positive_orphan_evidence :: proc(t: ^testing.T) {
	f := Orphan_Custody_Facts{
		registration = .Delivered, mode = .Foreground, process = .Absent,
		exact_binding = true, strictly_expired = true, verified_root = true,
		in_process_tree = true, committed_prefix = true,
	}
	testing.expect(t, custody_may_fence(f))
	for observation in ([2]Process_Observation{.Present, .Indeterminate}) {
		f.process = observation
		testing.expect(t, !custody_may_fence(f))
	}
	f.process = .Absent
	f.mode = .Composed
	testing.expect(t, !custody_may_fence(f))
	for phase in ([4]Run_Registration{.Queued, .Unresolved, .Pending_Report, .Unknown}) {
		f.registration = phase
		testing.expect(t, !custody_may_fence(f))
	}
	f.registration = .Stopped
	f.committed_prefix = false
	testing.expect(t, custody_may_fence(f))
	f.suspended = true
	testing.expect(t, !custody_may_fence(f))
}
