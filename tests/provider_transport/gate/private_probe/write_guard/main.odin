package main

// Negative visibility probe. It must fail to compile because write_guard is private.

import pt "../../../../../odin/providertransport"

main :: proc() {
	_ = pt.write_guard
}
