package main

// An external consumer of the public schedule APIs over one private root that
// the gate prepared with a cron source "job".

import "core:os"
import "../../odin/eventschedulefile"
import "../../odin/eventschedules"

main :: proc() {
	if len(os.args) != 2 {
		os.exit(2)
	}
	root := os.args[1]
	before, listed := eventschedulefile.read(root, "", false, 0)
	defer eventschedulefile.result_destroy(&before)
	if listed != .Ok || len(before.rows) != 1 || !before.rows[0].has_next || before.rows[0].next != 60 {
		os.exit(1)
	}
	after, cancelled := eventschedulefile.cancel(root, "job", 0)
	defer eventschedulefile.result_destroy(&after)
	if cancelled != .Ok || len(after.rows) != 1 || !after.rows[0].paused || after.rows[0].has_next {
		os.exit(1)
	}
	if !eventschedules.within_horizon(0, eventschedules.HORIZON) {
		os.exit(1)
	}
}
