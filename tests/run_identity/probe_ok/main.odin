package main

// The public surface a replay importer needs.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.reservation_permitted(.Unverified, .Unknown, .Unknown)
}
