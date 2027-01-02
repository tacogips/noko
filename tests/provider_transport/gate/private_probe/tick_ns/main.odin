package main

// Negative visibility probe. It must fail to compile because tick_ns is private.

import pt "../../../../../odin/providertransport"

main :: proc() {
	_ = pt.tick_ns
}
