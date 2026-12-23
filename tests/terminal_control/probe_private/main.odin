package main

// Must not compile: the named helpers are private.

import tc "../../../odin/tuicontrol"
import tui "../../../odin/tui"

main :: proc() {
	s: tc.State
	_ = tc.fail(&s, 0, .Stale)
	tc.latch(&s)
	_ = tc.issue(&s, 0, .Cancel, 0)
	tc.disarm(&s)
	_ = tui.worker_main(nil)
	_ = tui.run_control({})
}
