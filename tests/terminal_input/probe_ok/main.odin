package main

// The public surface of odin/terminalinput compiles for an outside package.

import input "../../../odin/terminalinput"

main :: proc() {
	s: input.State
	_ = input.step(&s, '/', 0)
	_ = input.tick(&s, 0)
	_ = input.draft(&s)
	_ = input.suffix("a", 1)
	_ = input.fits(0, 1)
	_ = input.row_matches("a", "a")
}
