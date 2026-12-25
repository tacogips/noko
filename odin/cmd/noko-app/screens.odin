#+build darwin
package main

import instances_screen "../../appscreens/instances"
import runs_screen "../../appscreens/runs"
import settings_screen "../../appscreens/settings"
import appshell "../../appshell"

// The registration list, in sidebar order. A new screen adds one line here and
// its import.
SCREENS := [?]appshell.Screen {
	runs_screen.SCREEN,
	instances_screen.SCREEN,
	settings_screen.SCREEN,
}
