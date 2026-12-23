#+build darwin
package main

// The public activity surface of runhost and sessionview compiles for an
// outside caller.

import runhost "../../../odin/runhost"
import sv "../../../odin/sessionview"

main :: proc() {
	_ = runhost.session_activity_read
	_ = runhost.session_activity_clock
	_ = runhost.Activity_Report{}
	_ = sv.event_time_of
	_ = sv.event_age
	_ = sv.activity_of
	_ = sv.activity_admit
	_ = sv.activity_publication
	_ = sv.Activity_Ctx{}
	_ = sv.Activity_Grant.Health
}
