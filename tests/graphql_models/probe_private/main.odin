#+build darwin
package main

// Every name here is internal to runhost. The build must refuse each one with
// a not exported diagnostic. A missing import cannot pass for a refusal.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.model_operation
	_ = runhost.Model_Ctx{}
	_ = runhost.choice_of
	_ = runhost.snap_ctx
	_ = runhost.adapter_name
	_ = runhost.effort_name
	_ = runhost.step_dispatches
	_ = runhost.render_model_json
	_ = runhost.lock_short
	_ = runhost.resync_named
}
