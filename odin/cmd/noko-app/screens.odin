#+build darwin
package main

import operations_screen "../../appscreens/operations"
import runs_screen "../../appscreens/runs"
import timeline_screen "../../appscreens/timeline"
import appshell "../../appshell"

// The registration list, in sidebar order. A new screen adds one line here and
// its import.
SCREENS := [?]appshell.Screen {
	runs_screen.SCREEN,
	timeline_screen.SCREEN,
	operations_screen.SCREEN,
}
