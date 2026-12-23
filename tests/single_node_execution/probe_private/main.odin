// Every name here is internal. The build must refuse each one with a not
// exported diagnostic. A missing import cannot pass for a refusal.
package main

import noderun "../../../odin/noderun"
import host "../../../odin/noderun/host"
import runhost "../../../odin/runhost"

main :: proc() {
	_ = noderun.json_parse
	_ = noderun.put_value
	_ = noderun.option_of
	_ = noderun.positive_u64
	_ = host.scratch_stage
	_ = host.admit
	_ = runhost.launch_snapshot
	_ = runhost.standalone_before_create
}
