package main

// Negative visibility probe. It must fail to compile because dial_proc is private.

import pt "../../../../../odin/providertransport"

main :: proc() {
	_ = pt.dial_proc
}
