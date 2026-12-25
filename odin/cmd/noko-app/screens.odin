#+build darwin
package main

import flows_screen "../../appscreens/flows"
import runs_screen "../../appscreens/runs"
import appshell "../../appshell"

// The registration list, in sidebar order. A new screen adds one line here and
// its import.
SCREENS := [?]appshell.Screen {
	runs_screen.SCREEN,
	flows_screen.SCREEN,
}
