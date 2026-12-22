package main

// Must not compile. Every name below is internal to runhost.

import "../../../odin/runhost"

main :: proc() {
	_ = runhost.blocked_line
	_ = runhost.BLOCKED_LINE_BYTES
	_ = runhost.select_disclose
	_ = runhost.select_blocker_admitted
	_ = runhost.rerun_grant_matches
	_ = runhost.rerun_blocked_report
}
