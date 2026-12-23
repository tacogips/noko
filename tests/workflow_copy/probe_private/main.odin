package main

// Must not compile. Every descriptor and recovery helper stays private.

import publisher "../../../odin/workflowcopy/local"

main :: proc() {
	_ = publisher.walk
	_ = publisher.retire
	_ = publisher.restore
	_ = publisher.remove_empty
	_ = publisher.write_file
	_ = publisher.Job
}
