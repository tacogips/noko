package main

// Negative probe. This program must fail to compile because the name it uses is
// private to odin/diffgraph. The gate asserts a nonzero compiler exit.

import dg "../../../odin/diffgraph"

main :: proc() {
	_ = dg.private_probe()
}
