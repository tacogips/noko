// The public surface of the task handover host compiles from outside.
package main

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.task_bind
	_ = runhost.task_request
	_ = runhost.task_seal
	_ = runhost.task_lookup
	_ = runhost.task_awaiting
	_ = runhost.task_sealed_packet
}
