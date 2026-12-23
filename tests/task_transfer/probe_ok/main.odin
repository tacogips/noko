#+build darwin
package main

// The public companion of the private probe. It only has to compile.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.task_claim
	_ = runhost.task_beat
	_ = runhost.task_settle
	_ = runhost.task_head
}
