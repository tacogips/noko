#+build darwin
package main

// The public snapshot surface of runhost and sessionsnapshot compiles for an
// outside caller.

import runhost "../../../odin/runhost"
import ss "../../../odin/sessionsnapshot"

main :: proc() {
	_ = runhost.session_snapshot_read
	_ = runhost.Snapshot_Read{}
	_ = ss.selector_of
	_ = ss.admit
	_ = ss.may_dispatch
	_ = ss.publishes
	_ = ss.status_name
	_ = ss.failure_code
	_ = ss.render_text
	_ = ss.Query_Ctx{}
	_ = ss.Selector.Snapshot
	_ = ss.Outcome.Confirmed
	_ = ss.Cause.Cancelled
}
