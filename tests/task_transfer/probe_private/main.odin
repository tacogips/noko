#+build darwin
package main

// Must not compile. Each name is private to odin/runhost.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.task_claim_once
	_ = runhost.task_bound_open
	_ = runhost.task_replay
	_ = runhost.task_advance
	_ = runhost.task_load_successor
}
