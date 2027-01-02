package main

// Must not compile: slots and the lookup are private to odin/envlive.

import live "../../../odin/envlive"

main :: proc() {
	slot: live.Slot
	state: live.State
	_ = live.find(nil, "alpha")
	_, _ = slot, state
}
