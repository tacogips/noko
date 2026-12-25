package main

import "core:os"
import runhost "../.."
import commandrun "../../../commandrun"
import pluginrun "../../../pluginrun"

main :: proc() {
	args := os.args
	// The guard of a command step is this same program.
	if len(args) == 2 && args[1] == commandrun.GUARD_VERB {
		os.exit(commandrun.guard_main())
	}
	if len(args) == 2 && args[1] == pluginrun.GUARD_VERB {
		os.exit(pluginrun.guard_main())
	}
	if len(args) < 2 {
		os.exit(2)
	}
	os.exit(runhost.process_main(args[1], args[2:]))
}
