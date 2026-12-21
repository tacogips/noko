package main

// Public surface of the explicit root result export, as an outside package
// sees it. It must compile. probe_private names internals and must not.

import rr "../../../odin/rootresult"
import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.root_result_export
	_ = runhost.Result_Outcome.Written
	_ = rr.decide
	_ = rr.emit
	_ = rr.Evidence{}
}
