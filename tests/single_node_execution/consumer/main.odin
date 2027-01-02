// An outside consumer of the public noderun API.
package main

import nr "../../../odin/noderun"
import "core:os"

main :: proc() {
	req: nr.Request
	if nr.parse(.Rrun, {"fail"}, &req).failure != .None {os.exit(1)}
	inputs: nr.Inputs
	defer nr.inputs_destroy(&inputs)
	prepared, failure := nr.prepare(&req, &inputs, context.allocator)
	defer nr.prepared_destroy(&prepared)
	if failure != .None || prepared.steps != 1 {os.exit(1)}
	gate: nr.Gate
	facts := nr.Facts{true, true, true, true, true, true, true, false}
	if !nr.admit_create(&gate, facts) || nr.admit_create(&gate, facts) {os.exit(1)}
}
