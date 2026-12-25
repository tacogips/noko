#+build darwin
package main

import runs_screen "../../appscreens/runs"
import topics_screen "../../appscreens/topics"
import appshell "../../appshell"

// The registration list, in sidebar order. A new screen adds one line here and
// its import.
SCREENS := [?]appshell.Screen {
	runs_screen.SCREEN,
	topics_screen.SCREEN,
}
