package main

// This program must not compile. Choosing a routine ID is private to the store.

import routinestore "../../../odin/routine/store"

main :: proc() {
	_, _ = routinestore.apply_with_id("/", "probe", "", {}, "", 0, nil, context.allocator)
}
