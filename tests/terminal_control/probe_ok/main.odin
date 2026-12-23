package main

import tc "../../../odin/tuicontrol"
import input "../../../odin/terminalinput"

main :: proc() {
	s: tc.State
	tc.start(&s, 0)
	e := tc.step(&s, {kind = .Tick, now = 100})
	k: input.State
	_, key := input.control_step(&k, 'c', 0)
	assert(e.kind == .Start && key == .Arm && tc.fits_budget(0, tc.delay_ms(0), tc.CYCLE_BOUND_MS))
}
