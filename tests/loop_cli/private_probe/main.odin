package main

// Negative probe. This program must fail to compile because render is private
// to odin/loopcli. The gate asserts the visibility diagnostic.

import lc "../../../odin/loopcli"

main :: proc() {
	_ = lc.render
}
