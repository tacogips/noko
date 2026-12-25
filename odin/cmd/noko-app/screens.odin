#+build darwin
package main

import operations_screen "../../appscreens/operations"
import instances_screen "../../appscreens/instances"
import flows_screen "../../appscreens/flows"
import runs_screen "../../appscreens/runs"
import timeline_screen "../../appscreens/timeline"
import settings_screen "../../appscreens/settings"
import topics_screen "../../appscreens/topics"
import appshell "../../appshell"

// The registration list, in sidebar order. A new screen adds one line here and
// its import.
SCREENS := [?]appshell.Screen {
	runs_screen.SCREEN,
	timeline_screen.SCREEN,
	operations_screen.SCREEN,
	instances_screen.SCREEN,
	settings_screen.SCREEN,
	flows_screen.SCREEN,
	topics_screen.SCREEN,
}
