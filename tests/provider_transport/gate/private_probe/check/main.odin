package main

// Negative visibility probe. It must fail to compile because check is private.

import pt "../../../../../odin/providertransport"

main :: proc() {
	_ = pt.check
}
