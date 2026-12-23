#+build darwin
package main

// Every name here is internal to runhost. The build must refuse each one with
// a not exported diagnostic.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.utc_event_time
	_ = runhost.progress_stamp_time
	_ = runhost.progress_emit_evidence
	_ = runhost.mon_drain
}
