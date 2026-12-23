package main

// Must not compile. The injectable ports stay private to the host package.

import rh "../../../odin/runhost"

main :: proc() {
	_ = rh.pb_execute
	ports: rh.PB_Ports
	_ = ports
}
