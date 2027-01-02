package main

// Negative probe. This program must fail to compile because the name it uses is
// private to odin/loopviews. The gate asserts a nonzero compiler exit.

import lv "../../../odin/loopviews"

main :: proc() {
	_ = lv.node_equal({}, {}, 0)
}
