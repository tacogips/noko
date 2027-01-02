#+build darwin
package main

// Every name here is internal to runhost and must be refused.

import runhost "../../../odin/runhost"

main :: proc() {
	_ = runhost.confirmed_root_row
	_ = runhost.family_read_open
	_ = runhost.session_read_observed
}
