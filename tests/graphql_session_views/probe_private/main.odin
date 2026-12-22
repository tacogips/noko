#+build darwin
package main

// Every name here is internal to runhost. The build must refuse each one with
// a not exported diagnostic. A missing import cannot pass for a refusal.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.family_view_of
	_ = runhost.family_view_read
	_ = runhost.progress_view_read
	_ = runhost.progress_manifest_bytes
	_ = runhost.session_stream_reason
	_ = runhost.observe_progress
	_ = runhost.progress_load_chain
	_ = runhost.progress_restore_head
	_ = runhost.Progress_Ctx{}
	_ = runhost.Progress_State{}
}
