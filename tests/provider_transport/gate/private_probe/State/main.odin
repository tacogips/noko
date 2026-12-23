package main

// Negative visibility probe. It must fail to compile because State is private.

import pt "../../../../../odin/providertransport"

main :: proc() {
	st: pt.State
	_ = st
}
