#+test
package publicconsole

import "core:testing"
import cv "../consoleview"

@(private = "file")
GRANTED :: Grant_State{true, true, true}

@(test)
admission_needs_every_caller_fact_and_grant :: proc(t: ^testing.T) {
	testing.expect_value(t, admit(GRANTED, ENTERED), Class.Ok)
	for caller in ([]Caller{{false, true, true}, {true, false, true}, {true, true, false}}) {
		testing.expect_value(t, admit(GRANTED, caller), Class.Unauthenticated)
	}
	for grant in ([]Grant_State{{false, true, true}, {true, false, true}, {true, true, false}}) {
		testing.expect_value(t, admit(grant, ENTERED), Class.Unauthenticated)
	}
}

@(test)
failures_after_entry_are_unavailable :: proc(t: ^testing.T) {
	healthy := Read_Facts{query = .Overview, sources = 1, store_ok = true, max_revision = 3, runs_ok = true}
	testing.expect_value(t, classify(.Ok, healthy), Class.Ok)
	testing.expect_value(t, classify(.Unauthenticated, healthy), Class.Unauthenticated)
	broken := [4]Read_Facts{healthy, healthy, healthy, healthy}
	broken[0].store_ok = false
	broken[1].sources = 0
	broken[2].runs_ok = false
	broken[3].max_revision = u64(cv.MAX_REVISION) + 1
	for facts in broken {
		testing.expect_value(t, classify(.Ok, facts), Class.Console_Unavailable)
	}
	// Only the overview depends on sources and runs.
	testing.expect_value(t, classify(.Ok, {query = .Instances, store_ok = true}), Class.Ok)
	testing.expect(t, list_complete(true, false))
	testing.expect(t, !list_complete(true, true) && !list_complete(false, false))
}

@(test)
revision_is_bounded_and_rows_are_not_truncated :: proc(t: ^testing.T) {
	testing.expect_value(t, latest(latest(0, 7), 2), u64(7))
	top, ok := revision_of(u64(cv.MAX_REVISION))
	testing.expect(t, ok && top == cv.MAX_REVISION)
	_, over := revision_of(u64(cv.MAX_REVISION) + 1)
	testing.expect(t, !over)
	testing.expect_value(t, shown(cv.MAX_KEYS + 8), cv.MAX_KEYS + 8)
}

@(test)
run_drift_is_detected_in_every_pinned_member :: proc(t: ^testing.T) {
	pinned := Pin{revision = 2, workflow = "report"}
	pinned.plan_revision[0], pinned.plan_instance[0] = 5, 6
	testing.expect(t, run_current(pinned, pinned, pinned.plan_revision))
	drifted := [4]Pin{pinned, pinned, pinned, pinned}
	drifted[0].revision = 3
	drifted[1].workflow = "other"
	drifted[2].plan_revision[0] = 9
	drifted[3].plan_instance[0] = 9
	for live in drifted {
		testing.expect(t, !run_current(pinned, live, pinned.plan_revision))
	}
	testing.expect(t, !run_current(pinned, pinned, pinned.plan_instance))
}
