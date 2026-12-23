package main

// An ordinary importer of the public transition.

import live "../../../odin/envlive"

main :: proc() {
	cache, ok := live.create(2)
	assert(ok)
	defer live.destroy(&cache)
	row := live.Observation{authority = true, live = true, identity = "alpha", revision = 1}
	assert(live.names_add(&row.names, "A"))
	first := live.apply(&cache, .Status, "alpha", row)
	assert(first.reason == .None && first.generation == 0 && first.names.count == 1)
	second := live.apply(&cache, .Reload, "alpha", row)
	assert(second.reason == .None && second.generation == 1)
	row.authority = false
	assert(live.apply(&cache, .Reload, "alpha", row).reason == .Revoked)
	kept, found := live.inspect(cache, "alpha")
	assert(found && kept.generation == 1)
}
