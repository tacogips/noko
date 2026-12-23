package main

// This program must not compile. It reaches for one private name of each owner.

import cg "../../../../odin/configgraph"
import lc "../../../../odin/localconfig"

main :: proc() {
	_ = cg.live
	_ = lc.publish
}
