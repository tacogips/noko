package main

// Must not compile. Every internal name of the guarded rerun entry is refused
// from outside the runhost package, so no caller can bypass the typed guard.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.rerun_derive_with
	_ = runhost.rerun_guard_admit
	_ = runhost.rerun_class
	_ = runhost.rerun_agrees
	_ = runhost.derive_request_ok
	_ = runhost.derive_run
	_ = runhost.publish_child
}
