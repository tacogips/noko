// Every name here must be refused. Storage, evidence and unchecked writes stay
// private to the host.
package main

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.task_store_open
	_ = runhost.task_write
	_ = runhost.task_evidence
	_ = runhost.task_session_open
	_ = runhost.task_create_schema
	_ = runhost.task_enroll
}
