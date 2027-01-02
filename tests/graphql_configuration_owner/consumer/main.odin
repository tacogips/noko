// External consumer of the public shared owner surface.
package main

import localconfig "../../../odin/localconfig"

main :: proc() {
	state := new(localconfig.Shared)
	defer free(state)
	name, named := localconfig.profile_name("default")
	assert(named)
	state.revision, state.active, state.count = 1, name, 1
	state.members[0] = {name = name, settings = localconfig.initial_settings()}

	assert(localconfig.owner_fence(1, "default", 1, "default", true) == .Admit)
	assert(localconfig.owner_fence(1, "default", 0, "default", true) == .Conflict)
	assert(localconfig.shared_create(state, "other", 1) == .Admit && state.revision == 2)
	assert(localconfig.shared_switch(state, "other") == .Admit && state.revision == 3)
	assert(localconfig.shared_remove(state, "other") == .Invalid && state.revision == 3)

	image := make([]u8, localconfig.SHARED_MAX_BYTES)
	defer delete(image)
	scratch := make([]u8, localconfig.SHARED_MAX_BYTES)
	defer delete(scratch)
	n, fits := localconfig.render_shared(state, image)
	assert(fits)
	again := new(localconfig.Shared)
	defer free(again)
	assert(localconfig.parse_shared(image[:n], again, scratch))
	assert(again.revision == 3 && again.count == 2)
}
