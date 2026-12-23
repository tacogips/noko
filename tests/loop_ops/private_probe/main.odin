package main

// Must not compile. The JSON reader is private to odin/loopops.

import lo "../../../odin/loopops"

main :: proc() {
	_, _ = lo.parse_json(nil, context.allocator)
}
