package main

// An ordinary importer of the public domain surface.

import ins "../../../odin/instances"

main :: proc() {
	result := ins.execute({"/nonexistent-instance-store", "local", .User}, {verb = .List})
	defer ins.result_release(&result)
	assert(result.error == .Unsafe && len(result.items) == 0)
}
