package main

// Must not compile: publication is private to odin/instances.

import ins "../../../odin/instances"

main :: proc() {
	_ = ins.publish(0, nil)
}
